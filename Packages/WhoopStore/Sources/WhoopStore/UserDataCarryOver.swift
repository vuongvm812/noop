import Foundation
import GRDB

// MARK: - Restore: keep the v51 user data a pre-v51 backup cannot hold
//
// `UserDataMigration` removed the UserDefaults values once they were in the live database, so replacing that
// database with a backup made before v51 would lose them: nothing is left to migrate them from again.

extension WhoopStore {

    private static let userDataMigrationId = "v51-user-data-tables"

    /// The v51 tables and their columns.
    private static let userDataColumns: [(table: String, columns: String)] = [
        ("unmatchedRoute", "startTs, sport, routePolyline, routePointsJSON"),
        ("dismissedSleep", "deviceId, startTs, endTs, managementVisible"),
        ("dismissedWorkout", "deviceId, startTs, endTs"),
        ("dismissedSuggestion", "startTs, endTs"),
        ("caffeineIntake", "id, ts, mg, externalId"),
        ("hydrationEntry", "id, day, ts, amountMl"),
        ("moment", "ts"),
        ("sleepMark", "ts"),
    ]

    /// Before the database at `stagedPath` replaces the one at `currentPath`, copy into it the user data it
    /// predates. Acts only when the staged database is from before v51 and the current one is not. The
    /// staged database is then migrated to the current schema and left as a single file.
    ///
    /// Rows the staged database already has win. A route whose workout the staged database lacks is kept in
    /// `unmatchedRoute`.
    public static func carryOverUserData(from currentPath: String, into stagedPath: String) throws {
        let files = FileManager.default
        guard files.fileExists(atPath: currentPath), files.fileExists(atPath: stagedPath) else { return }

        var config = Configuration()
        config.busyMode = .timeout(5)
        let current = try appliedMigrations(at: currentPath, configuration: config)
        guard current.contains(userDataMigrationId) else { return }

        let staged = try DatabaseQueue(path: stagedPath, configuration: config)
        let applied = try staged.read { try appliedMigrations($0) }
        // No bookkeeping at all is not a database of ours; the restore's own gates judge it.
        guard !applied.isEmpty, !applied.contains(userDataMigrationId) else { return }
        try makeMigrator().migrate(staged)

        try staged.writeWithoutTransaction { db in
            try db.execute(sql: "ATTACH DATABASE ? AS live", arguments: [currentPath])
            do {
                try db.inTransaction {
                    try copyUserData(db)
                    return .commit
                }
            } catch {
                try? db.execute(sql: "DETACH DATABASE live")
                throw error
            }
            try db.execute(sql: "DETACH DATABASE live")
            // Leaving WAL checkpoints it and removes the sidecars.
            let mode = try String.fetchOne(db, sql: "PRAGMA journal_mode = DELETE")
            guard mode == "delete" else {
                throw DatabaseError(resultCode: .SQLITE_BUSY, message: "staged database stayed in WAL mode")
            }
        }
        try staged.close()
        // Apple's SQLite can leave the sidecars behind; outside WAL mode nothing reads them.
        for suffix in ["-wal", "-shm"] where files.fileExists(atPath: stagedPath + suffix) {
            try files.removeItem(atPath: stagedPath + suffix)
        }
    }

    private static func appliedMigrations(_ db: Database) throws -> [String] {
        try db.tableExists("grdb_migrations")
            ? String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations") : []
    }

    private static func appliedMigrations(at path: String, configuration: Configuration) throws -> [String] {
        let queue = try DatabaseQueue(path: path, configuration: configuration)
        defer { try? queue.close() }
        return try queue.read { try appliedMigrations($0) }
    }

    /// `main` is the staged database, `live` the one being replaced.
    private static func copyUserData(_ db: Database) throws {
        for (table, columns) in userDataColumns {
            try db.execute(sql: "INSERT OR IGNORE INTO main.\(table) (\(columns)) SELECT \(columns) FROM live.\(table)")
        }
        try db.execute(sql: """
            UPDATE main.workout SET routePolyline = l.routePolyline, routePointsJSON = l.routePointsJSON
            FROM live.workout AS l
            WHERE l.deviceId = workout.deviceId AND l.startTs = workout.startTs AND l.sport = workout.sport
              AND l.routePolyline IS NOT NULL AND workout.routePolyline IS NULL
            """)
        // Routes of workouts the backup does not have. With two for one (startTs, sport), the one with
        // measurements is inserted first and so is the one kept.
        try db.execute(sql: """
            INSERT OR IGNORE INTO main.unmatchedRoute (startTs, sport, routePolyline, routePointsJSON)
            SELECT l.startTs, l.sport, l.routePolyline, l.routePointsJSON FROM live.workout AS l
            WHERE l.routePolyline IS NOT NULL AND NOT EXISTS (SELECT 1 FROM main.workout AS w
                  WHERE w.deviceId = l.deviceId AND w.startTs = l.startTs AND w.sport = l.sport)
            ORDER BY l.routePointsJSON IS NULL
            """)
        // The same workout may be there under another device id.
        try UserDataMigration.attachUnmatchedRoutes(db)
    }
}
