import XCTest
import GarminCloud
import SQLite3
import WhoopStore
@testable import Strand

/// The `.noopbak` carries everything: a real migrated database with a row in EVERY table, plus every
/// settings key, goes through export → wipe → restore and comes back unchanged.
final class BackupCompleteRoundTripTests: XCTestCase {

    private var tmp: URL!
    private var suites: [String] = []

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("backup-complete-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tmp)
        for name in suites { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
    }

    private func freshDefaults() throws -> (UserDefaults, String) {
        let name = "backup-complete-\(UUID().uuidString)"
        suites.append(name)
        return (try XCTUnwrap(UserDefaults(suiteName: name)), name)
    }

    /// Run `sql` on the database at `path` and return each row as "column=value|…".
    @discardableResult
    private func sql(_ path: String, _ sql: String) throws -> [String] {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open(path, &db) == SQLITE_OK else { throw SQLError("open \(path)") }
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw SQLError("\(String(cString: sqlite3_errmsg(db))): \(sql)")
        }
        var rows: [String] = []
        var code = sqlite3_step(statement)
        while code == SQLITE_ROW {
            rows.append((0..<sqlite3_column_count(statement)).map { i in
                let name = String(cString: sqlite3_column_name(statement, i))
                let value = sqlite3_column_text(statement, i).map { String(cString: $0) } ?? "NULL"
                return "\(name)=\(value)"
            }.joined(separator: "|"))
            code = sqlite3_step(statement)
        }
        guard code == SQLITE_DONE else { throw SQLError("\(String(cString: sqlite3_errmsg(db))): \(sql)") }
        return rows
    }

    private struct SQLError: Error {
        let message: String
        init(_ message: String) { self.message = message }
    }

    private func tables(_ path: String) throws -> [String] {
        try sql(path, """
            SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' ORDER BY name
            """).map { String($0.dropFirst("name=".count)) }
    }

    /// One row in every table, filling each column by its declared type.
    private func seedEveryTable(_ path: String) throws {
        for table in try tables(path) where table != "grdb_migrations" {
            let columns = try sql(path, "SELECT name, type FROM pragma_table_info('\(table)')").map { row in
                row.components(separatedBy: "|").map { String($0.drop { $0 != "=" }.dropFirst()) }
            }
            let names = columns.map { "\"\($0[0])\"" }.joined(separator: ", ")
            let values = columns.map { column -> String in
                let type = column[1].uppercased()
                if type.contains("INT") || type.contains("BOOL") { return "1" }
                if type.contains("REAL") || type.contains("DOUB") { return "1.5" }
                if type.contains("BLOB") { return "x'010203'" }
                return "'seed-\(column[0])'"
            }.joined(separator: ", ")
            try sql(path, "INSERT OR REPLACE INTO \"\(table)\" (\(names)) VALUES (\(values))")
        }
    }

    /// Every table's rows, sorted.
    private func dump(_ path: String) throws -> [String: [String]] {
        var out: [String: [String]] = [:]
        for table in try tables(path) { out[table] = try sql(path, "SELECT * FROM \"\(table)\"").sorted() }
        return out
    }

    private func sample(_ kind: BackupSettings.Kind, _ key: String) -> Any {
        switch kind {
        case .int: return 1
        case .double: return 1_700_000_000.0
        case .string:
            switch key {
            case "behavior.smartAlarmWeekdays": return "[2,3]"
            case "noop.appLanguage": return "fr"
            default: return "value-\(key)"
            }
        }
    }

    func testEveryTableAndSettingSurvivesExportWipeRestore() async throws {
        let source = tmp.appendingPathComponent("source.sqlite").path
        let store = try await WhoopStore(path: source)
        try seedEveryTable(source)   // a plain connection, so foreign keys are off
        try await store.upsertWorkouts([WorkoutRow(
            startTs: 100, endTs: 700, sport: "Running", source: "manual", durationS: 600, energyKcal: 80,
            avgHr: 140, maxHr: 170, strain: 8, distanceM: 1500, zonesJSON: nil, notes: "n", steps: 900)],
            deviceId: "my-whoop")
        try await store.setWorkoutRoutes([StoredRoute(startTs: 100, sport: "Running", polyline: "_p~iF~ps|U",
                                                      pointsJSON: "[]")])
        try sql(source, "PRAGMA wal_checkpoint(TRUNCATE)")
        let before = try dump(source)
        for (table, rows) in before { XCTAssertFalse(rows.isEmpty, "\(table) was not seeded") }
        XCTAssertTrue(before["workout"]?.contains { $0.contains("routePolyline=_p~iF~ps|U") } ?? false)

        // Every key this platform stores, written the way the app stores it.
        let wire = BackupSettings.whitelist.filter { BackupSettings.appleDefaultsKey[$0.key] != nil }
        var values: [String: Any] = [:]
        for (key, kind) in wire { values[key] = sample(kind, key) }
        let (from, _) = try freshDefaults()
        BackupSettings.apply(values, to: from)
        let snapshot = BackupSettings.snapshot(from: from)
        XCTAssertEqual(snapshot.keys.sorted(), wire.keys.sorted(), "every stored key must export")

        let backup = tmp.appendingPathComponent("full.noopbak")
        try DataBackup.writeBackupForTesting(databaseAt: URL(fileURLWithPath: source), to: backup,
                                             settings: snapshot)

        let live = tmp.appendingPathComponent("live.sqlite").path   // a wiped install
        let (to, _) = try freshDefaults()
        guard case .imported = DataBackup.restore(from: backup, toDatabaseAt: live, settingsDefaults: to) else {
            return XCTFail("restore failed")
        }
        XCTAssertEqual(try dump(live), before)
        XCTAssertEqual(BackupSettings.encode(BackupSettings.snapshot(from: to)), BackupSettings.encode(snapshot))
    }

    func testGarminCloudRouteSeriesAndLapsSurviveExportWipeRestore() async throws {
        let source = tmp.appendingPathComponent("cloud.sqlite").path
        let store = try await WhoopStore(path: source)
        let start = 1_790_000_000
        let activity = GarminActivity(
            id: 7, typeKey: "running", startTs: start, startLocal: nil, durationS: 600, elapsedS: 600,
            distanceM: 1500, avgHr: 140, maxHr: 170, calories: 80, aerobicTE: nil, anaerobicTE: nil, vo2max: nil)
        _ = try await GarminCloudWriter.persist(activities: [activity], vo2: [], into: store)
        let detail = GarminActivityDetail(
            series: [GarminActivityPoint(ts: start, hr: 140, speedMps: 2.5)],
            track: [GarminTrackPoint(lat: 10.5, lon: 106.5, elevationM: 12, tMs: Int64(start) * 1000),
                    GarminTrackPoint(lat: 10.51, lon: 106.51, tMs: Int64(start + 60) * 1000)],
            laps: [GarminLap(startTs: start, durationS: 600, distanceM: 1500)])
        try await GarminCloudDetailSync.persist(detail, of: activity, into: store)
        let route = try await store.workoutRoute(startTs: start, sport: "Running")
        try sql(source, "PRAGMA wal_checkpoint(TRUNCATE)")

        let backup = tmp.appendingPathComponent("cloud.noopbak")
        try DataBackup.writeBackupForTesting(databaseAt: URL(fileURLWithPath: source), to: backup, settings: [:])
        let live = tmp.appendingPathComponent("cloud-live.sqlite").path
        let (defaults, _) = try freshDefaults()
        guard case .imported = DataBackup.restore(from: backup, toDatabaseAt: live, settingsDefaults: defaults) else {
            return XCTFail("restore failed")
        }

        let restored = try await WhoopStore(path: live)
        let restoredRoute = try await restored.workoutRoute(startTs: start, sport: "Running")
        XCTAssertNotNil(route?.pointsJSON)
        XCTAssertEqual(restoredRoute, route)
        let speed = try await restored.deviceMetricSamples(deviceId: "garmin-cloud", kind: .speedMps,
                                                           from: start, to: start + 600)
        XCTAssertEqual(speed.map(\.value), [2.5])
        let details = await GarminCloudActivityDetails.covering(from: start, to: start + 600, in: restored)
        XCTAssertEqual(details?.laps, detail.laps)
    }

    /// A backup in the v50 shape, holding one workout at (100, Running).
    private func preV51Backup() async throws -> URL {
        let old = tmp.appendingPathComponent("old.sqlite").path
        var seed: WhoopStore? = try await WhoopStore(path: old)
        try await seed?.upsertWorkouts([WorkoutRow(
            startTs: 100, endTs: 700, sport: "Running", source: "manual", durationS: 600, energyKcal: nil,
            avgHr: nil, maxHr: nil, strain: nil, distanceM: nil, zonesJSON: nil, notes: nil, steps: nil)],
            deviceId: "my-whoop")
        seed = nil
        for statement in ["ALTER TABLE workout DROP COLUMN routePolyline",
                          "ALTER TABLE workout DROP COLUMN routePointsJSON",
                          "DROP TABLE unmatchedRoute", "DROP TABLE dismissedSleep", "DROP TABLE dismissedWorkout",
                          "DROP TABLE dismissedSuggestion", "DROP TABLE caffeineIntake",
                          "DROP TABLE hydrationEntry", "DROP TABLE moment", "DROP TABLE sleepMark",
                          "DELETE FROM grdb_migrations WHERE identifier = 'v51-user-data-tables'",
                          "PRAGMA wal_checkpoint(TRUNCATE)"] {
            try sql(old, statement)
        }
        let backup = tmp.appendingPathComponent("old.noopbak")
        try DataBackup.writeBackupForTesting(databaseAt: URL(fileURLWithPath: old), to: backup)
        return backup
    }

    /// A backup made before routes were columns: it restores and migrates, and the routes this install
    /// still holds in UserDefaults end up on the restored workout.
    func testAPreChangeBackupRestoresAndReceivesTheLegacyRoutes() async throws {
        let backup = try await preV51Backup()

        let live = tmp.appendingPathComponent("live.sqlite").path
        let (defaults, _) = try freshDefaults()
        defaults.set(Data(#"{"100|Running":{"polyline":"abc","distanceM":5}}"#.utf8),
                     forKey: UserDataMigration.routesKey)
        guard case .imported = DataBackup.restore(from: backup, toDatabaseAt: live, settingsDefaults: defaults) else {
            return XCTFail("an older backup must restore")
        }
        let store = try await WhoopStore(path: live)
        try UserDataMigration.run(store: store, defaults: defaults)
        let route = try await store.workoutRoute(startTs: 100, sport: "Running")
        XCTAssertEqual(route?.polyline, "abc")
    }

    func testRestoringAPreV51BackupKeepsThisInstallsMomentsAndRoutes() async throws {
        let backup = try await preV51Backup()
        let live = tmp.appendingPathComponent("live.sqlite").path
        var current: WhoopStore? = try await WhoopStore(path: live)
        try await current?.upsertWorkouts([WorkoutRow(
            startTs: 100, endTs: 700, sport: "Running", source: "manual", durationS: 600, energyKcal: nil,
            avgHr: nil, maxHr: nil, strain: nil, distanceM: nil, zonesJSON: nil, notes: nil, steps: nil)],
            deviceId: "my-whoop")
        try await current?.setWorkoutRoutes([StoredRoute(startTs: 100, sport: "Running", polyline: "abc",
                                                         pointsJSON: "[]")])
        current = nil
        try sql(live, "INSERT INTO moment (ts) VALUES (555)")

        let (defaults, _) = try freshDefaults()
        guard case .imported = DataBackup.restore(from: backup, toDatabaseAt: live, settingsDefaults: defaults) else {
            return XCTFail("an older backup must restore")
        }
        let restored = try await WhoopStore(path: live)
        let route = try await restored.workoutRoute(startTs: 100, sport: "Running")
        XCTAssertEqual(route?.polyline, "abc")
        XCTAssertEqual(try sql(live, "SELECT ts FROM moment"), ["ts=555"])
    }

    func testExportPreparationMovesUserDefaultsDataIntoTheDatabase() async throws {
        let path = tmp.appendingPathComponent("export.sqlite").path
        let (defaults, _) = try freshDefaults()
        defaults.set([777.0], forKey: UserDataMigration.momentsKey)
        try await DataBackup.moveUserDataIntoDatabase(at: path, defaults: defaults)
        XCTAssertEqual(try sql(path, "SELECT ts FROM moment"), ["ts=777"])
    }

    func testExportPreparationFailsWhenTheDataCannotBeMoved() async throws {
        let path = tmp.appendingPathComponent("blocked.sqlite").path
        var seed: WhoopStore? = try await WhoopStore(path: path)
        _ = seed
        seed = nil
        try sql(path, "CREATE TRIGGER blocked BEFORE INSERT ON moment BEGIN SELECT RAISE(ABORT, 'no'); END")
        let (defaults, _) = try freshDefaults()
        defaults.set([777.0], forKey: UserDataMigration.momentsKey)
        do {
            try await DataBackup.moveUserDataIntoDatabase(at: path, defaults: defaults)
            XCTFail("a failed move must fail the export")
        } catch {
            XCTAssertNotNil(defaults.array(forKey: UserDataMigration.momentsKey))
        }
    }

    /// Restore a settings-only change over `current` and return the resulting defaults.
    private func restore(settings: [String: Any], over current: [String: Any]) async throws -> UserDefaults {
        let source = tmp.appendingPathComponent("settings-source.sqlite").path
        var seed: WhoopStore? = try await WhoopStore(path: source)
        _ = seed
        seed = nil
        try sql(source, "PRAGMA wal_checkpoint(TRUNCATE)")
        let backup = tmp.appendingPathComponent("settings-\(UUID().uuidString).noopbak")
        try DataBackup.writeBackupForTesting(databaseAt: URL(fileURLWithPath: source), to: backup,
                                             settings: settings)
        let (defaults, _) = try freshDefaults()
        for (key, value) in current { defaults.set(value, forKey: key) }
        let live = tmp.appendingPathComponent("settings-live-\(UUID().uuidString).sqlite").path
        guard case .imported = DataBackup.restore(from: backup, toDatabaseAt: live, settingsDefaults: defaults) else {
            throw SQLError("restore failed")
        }
        return defaults
    }

    func testARestoreThatTurnsTheSmartAlarmOffLeavesADisarmPending() async throws {
        let key = DataBackup.smartAlarmDisarmPendingKey
        let off = try await restore(settings: ["behavior.smartAlarmEnabled": 0],
                                    over: ["behavior.smartAlarmEnabled": true])
        XCTAssertTrue(off.bool(forKey: key))
        let neverOn = try await restore(settings: ["behavior.smartAlarmEnabled": 0], over: [:])
        XCTAssertFalse(neverOn.bool(forKey: key))
        let on = try await restore(settings: ["behavior.smartAlarmEnabled": 1], over: [key: true])
        XCTAssertFalse(on.bool(forKey: key))
    }

    func testARestoreThatRedirectsOrStartsAISendsClearsTheConsent() async throws {
        let consent = "ai.dataConsent"
        let redirected = try await restore(settings: ["ai.provider": "gemini"], over: [consent: true])
        XCTAssertFalse(redirected.bool(forKey: consent))
        let briefTurnedOn = try await restore(settings: ["coachBrief.enabled": 1], over: [consent: true])
        XCTAssertFalse(briefTurnedOn.bool(forKey: consent))
        let unchanged = try await restore(settings: ["ai.provider": "openAI", "coachBrief.enabled": 1],
                                          over: [consent: true, "coachBrief.enabled": true])
        XCTAssertTrue(unchanged.bool(forKey: consent))
    }

    func testAShortcutNameCannotAddURLParameters() throws {
        let url = try XCTUnwrap(MacActions.shortcutURL(for: "a&input=text&text=b #c"))
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        XCTAssertEqual(items, [URLQueryItem(name: "name", value: "a&input=text&text=b #c")])
        XCTAssertNil(MacActions.shortcutURL(for: "  "))
    }

    func testABackupFromANewerSchemaIsRefusedAndTheLiveDatabaseKept() async throws {
        let future = tmp.appendingPathComponent("future.sqlite").path
        var seed: WhoopStore? = try await WhoopStore(path: future)
        _ = seed
        seed = nil
        try sql(future, "INSERT INTO grdb_migrations (identifier) VALUES ('v999-from-the-future')")
        try sql(future, "PRAGMA wal_checkpoint(TRUNCATE)")
        let backup = tmp.appendingPathComponent("future.noopbak")
        try DataBackup.writeBackupForTesting(databaseAt: URL(fileURLWithPath: future), to: backup)

        let live = tmp.appendingPathComponent("live.sqlite")
        try Data("untouched".utf8).write(to: live)
        let (defaults, _) = try freshDefaults()
        guard case .failure(let message) = DataBackup.restore(from: backup, toDatabaseAt: live.path,
                                                              settingsDefaults: defaults) else {
            return XCTFail("a newer-schema backup must be refused")
        }
        XCTAssertTrue(message.contains("newer version"), message)
        XCTAssertEqual(try Data(contentsOf: live), Data("untouched".utf8))
    }
}
