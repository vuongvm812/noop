import XCTest
import GRDB
@testable import WhoopStore

/// Restoring a backup made before v51 keeps the user data this install already moved into the database.
final class UserDataCarryOverTests: XCTestCase {

    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("UserDataCarryOverTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    private func path(_ name: String) -> String { directory.appendingPathComponent(name).path }

    private func workout(_ startTs: Int, _ sport: String) -> WorkoutRow {
        WorkoutRow(startTs: startTs, endTs: startTs + 600, sport: sport, source: "manual", durationS: 600,
                   energyKcal: nil, avgHr: nil, maxHr: nil, strain: nil, distanceM: nil, zonesJSON: nil,
                   notes: nil, steps: nil)
    }

    /// A pre-v51 database in WAL mode, as a copied backup is, holding one workout at 100.
    private func makeStaged() throws -> String {
        let staged = path("staged.sqlite")
        let pool = try DatabasePool(path: staged)
        try WhoopStore.makeMigrator().migrate(pool, upTo: "v50-garmin-activity-peak-total-energy")
        try pool.write { db in
            try db.execute(sql: """
                INSERT INTO workout (deviceId, startTs, endTs, sport, source)
                VALUES ('my-whoop', 100, 700, 'Running', 'manual')
                """)
        }
        try pool.close()
        return staged
    }

    private func makeCurrent() async throws -> WhoopStore {
        let store = try await WhoopStore(path: path("current.sqlite"))
        try await store.upsertWorkouts([workout(100, "Running"), workout(900, "Cycling")], deviceId: "my-whoop")
        try await store.setWorkoutRoutes([
            StoredRoute(startTs: 100, sport: "Running", polyline: "kept", pointsJSON: "[1]"),
            StoredRoute(startTs: 900, sport: "Cycling", polyline: "newer", pointsJSON: "[2]"),
            StoredRoute(startTs: 555, sport: "Hiking", polyline: "orphan", pointsJSON: nil),
        ])
        try await store.addDismissedSleep(deviceId: "strap-a", startTs: 10, endTs: 20)
        try await store.addDismissedWorkout(deviceId: "strap-b", startTs: 30, endTs: 40)
        try await store.addDismissedSuggestion(startTs: 50, endTs: 60, cutoffTs: 0, keep: 10)
        try await store.upsertCaffeine([CaffeineRow(id: "c", ts: 70, mg: 80, externalId: nil)])
        try await store.addHydrationRow(HydrationRow(id: "h", day: "2026-01-02", ts: 80, amountMl: 237),
                                        totalDeviceId: "hydration", totalKey: "hydration")
        try await store.addMark(.moment, ts: 90)
        try await store.addMark(.sleepMark, ts: 95)
        return store
    }

    func testAPreV51BackupReceivesTheCurrentUserData() async throws {
        // The current store stays open, so its rows are still in its WAL.
        let current = try await makeCurrent()
        let staged = try makeStaged()

        try WhoopStore.carryOverUserData(from: path("current.sqlite"), into: staged)

        XCTAssertFalse(FileManager.default.fileExists(atPath: staged + "-wal"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: staged + "-shm"))
        var readonly = Configuration()
        readonly.readonly = true
        let queue = try DatabaseQueue(path: staged, configuration: readonly)
        try await queue.read { db in
            XCTAssertEqual(try String.fetchOne(db, sql: """
                SELECT routePolyline || routePointsJSON FROM workout WHERE startTs = 100
                """), "kept[1]")
            XCTAssertEqual(try String.fetchAll(db, sql: """
                SELECT routePolyline FROM unmatchedRoute ORDER BY startTs
                """), ["orphan", "newer"])
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT deviceId FROM dismissedSleep"), "strap-a")
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT deviceId FROM dismissedWorkout"), "strap-b")
            for table in ["dismissedSuggestion", "caffeineIntake", "hydrationEntry", "moment", "sleepMark"] {
                XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \(table)"), 1, table)
            }
        }
        _ = current
    }

    func testABackupThatAlreadyHasTheTablesIsLeftAlone() async throws {
        let current = try await makeCurrent()
        let other = try await WhoopStore(path: path("staged.sqlite"))
        try await other.checkpointWAL()

        try WhoopStore.carryOverUserData(from: path("current.sqlite"), into: path("staged.sqlite"))

        let moments = try await other.marks(.moment)
        XCTAssertEqual(moments, [])
        _ = current
    }

    func testNoCurrentDatabaseDoesNothing() throws {
        let staged = try makeStaged()
        try WhoopStore.carryOverUserData(from: path("absent.sqlite"), into: staged)
        let tables = try DatabaseQueue(path: staged).read { try $0.tableExists("moment") }
        XCTAssertFalse(tables)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path("absent.sqlite")))
    }
}
