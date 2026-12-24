import Foundation
import GRDB

/// Two ways of asking "did the database move?", for readers that want to skip repeated work. Both values
/// are only ever compared with another from the same process, so nothing here is stored or crosses platforms.
extension WhoopStore {

    /// Sensor streams, witnessed by their newest rowid: too large to read, and append-mostly.
    private static let streamTables: Set<String> = [
        "hrSample", "ppgHrSample", "rrInterval", "event", "spo2Sample", "skinTempSample", "respSample",
        "gravitySample", "stepSample", "sleepStateSample", "deviceMetricSample", "ecgWaveformSample",
        "ppgWaveformSample", "rawImuSample", "v18AuxSample", "ouraRaw",
    ]

    /// Bookkeeping no screen renders from the database, and that moves on its own during a sync.
    private static let bookkeepingTables: Set<String> = [
        "grdb_migrations", "battery", "rawBatch", "cursors", "device", "pairedDevice", "garminSyncedFile",
    ]

    /// A token that moves whenever any connection commits a write. Cheap: one pragma, no table read, and it
    /// never waits behind a writer. Equal tokens mean a memoized read is still exact.
    public func changeToken() throws -> Int {
        // `data_version` reports commits made by OTHER connections, so it is asked of a connection that
        // never writes. An in-memory store has one connection and counts its own changed rows instead.
        guard dbWriter is DatabasePool else {
            return try dbWriter.writeWithoutTransaction { db in
                try Int.fetchOne(db, sql: "SELECT total_changes()") ?? 0
            }
        }
        if versionProbe == nil {
            var config = Configuration()
            config.readonly = true
            versionProbe = try DatabaseQueue(path: dbWriter.path, configuration: config)
        }
        return try versionProbe!.inDatabase { db in try Int.fetchOne(db, sql: "PRAGMA data_version") ?? 0 }
    }

    /// `(count, maxTs)` of the measured and the PPG-derived heart rate in a window, the two tables
    /// `hrSamples` reads as one series.
    public func hrUnionFingerprint(deviceId: String, from: Int, to: Int) throws -> String {
        try dbWriter.read { db in
            let row = try Row.fetchOne(db, sql: """
                SELECT (SELECT COUNT(*) FROM hrSample WHERE deviceId = :d AND ts >= :f AND ts <= :t) AS hc,
                       (SELECT COALESCE(MAX(ts), 0) FROM hrSample WHERE deviceId = :d AND ts >= :f AND ts <= :t) AS hm,
                       (SELECT COUNT(*) FROM ppgHrSample WHERE deviceId = :d AND ts >= :f AND ts <= :t) AS pc,
                       (SELECT COALESCE(MAX(ts), 0) FROM ppgHrSample WHERE deviceId = :d AND ts >= :f AND ts <= :t) AS pm
                """, arguments: ["d": deviceId, "f": from, "t": to])!
            return "\(row["hc"] as Int):\(row["hm"] as Int):\(row["pc"] as Int):\(row["pm"] as Int)"
        }
    }

    /// A digest of what the screens can show: every row of every derived or imported table, and the newest
    /// rowid of each sensor stream. Unlike `changeToken`, a rewrite of identical rows leaves it unchanged.
    /// `nonisolated`: it runs on a reader of the pool and does not queue the store actor.
    public nonisolated func viewDataFingerprint() async throws -> Int {
        try await registryWriter.read { db in
            let tables = try String.fetchAll(db, sql: """
                SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' ORDER BY name
                """)
            var hasher = Hasher()
            for table in tables where !Self.bookkeepingTables.contains(table) {
                hasher.combine(table)
                if Self.streamTables.contains(table) {
                    hasher.combine(try Int.fetchOne(db, sql: "SELECT MAX(rowid) FROM \(table)"))
                    continue
                }
                try Self.combineRows(of: table, into: &hasher, db)
            }
            return hasher.finalize()
        }
    }

    /// The `workout` table's share of `viewDataFingerprint`, cheap enough to ask on every refresh.
    /// The GPS points are left out: they are most of the table's bytes, and `routePolyline` is written with
    /// them. `nonisolated` for the same reason.
    public nonisolated func workoutFingerprint() async throws -> Int {
        try await registryWriter.read { db in
            var hasher = Hasher()
            let columns = try db.columns(in: "workout").map(\.name).filter { $0 != "routePointsJSON" }
            try Self.combineRows(of: "workout", columns: columns.joined(separator: ", "), into: &hasher, db)
            return hasher.finalize()
        }
    }

    /// Order-independent over rows (a sum of per-row hashes), so a delete-and-reinsert of the same rows does
    /// not read as a change.
    private static func combineRows(of table: String, columns: String = "*", into hasher: inout Hasher,
                                    _ db: Database) throws {
        var sum = 0, count = 0
        let rows = try Row.fetchCursor(db, sql: "SELECT \(columns) FROM \(table)")
        while let row = try rows.next() {
            var rowHasher = Hasher()
            for (_, value) in row { rowHasher.combine(value) }
            sum &+= rowHasher.finalize()
            count += 1
        }
        hasher.combine(count)
        hasher.combine(sum)
    }
}
