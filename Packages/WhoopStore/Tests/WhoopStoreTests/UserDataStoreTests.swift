import XCTest
import GRDB
@testable import WhoopStore

/// v51: the user data that moved from UserDefaults into tables, and the migration that moves it.
final class UserDataStoreTests: XCTestCase {

    private var suiteName = ""
    private var defaults: UserDefaults!

    override func setUp() {
        suiteName = "UserDataStoreTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
    }

    private func workout(_ startTs: Int, _ sport: String) -> WorkoutRow {
        WorkoutRow(startTs: startTs, endTs: startTs + 600, sport: sport, source: "manual", durationS: 600,
                   energyKcal: nil, avgHr: nil, maxHr: nil, strain: nil, distanceM: nil, zonesJSON: nil,
                   notes: nil, steps: nil)
    }

    func testSchemaVersionMatchesTheNewestMigration() {
        XCTAssertEqual(WhoopStoreInfo.schemaId, "v52-ecg-capture")
        XCTAssertTrue(WhoopStoreInfo.schemaId.hasPrefix("v\(WhoopStoreInfo.schemaVersion)-"))
    }

    func testNewerSchemaIsOneWithAnUnknownMigration() {
        let known = WhoopStore.makeMigrator().migrations
        XCTAssertFalse(WhoopStoreInfo.isNewerSchema(appliedMigrations: known))
        XCTAssertFalse(WhoopStoreInfo.isNewerSchema(appliedMigrations: Array(known.prefix(10))))
        XCTAssertTrue(WhoopStoreInfo.isNewerSchema(appliedMigrations: known + ["v53-from-the-future"]))
    }

    func testV51KeepsExistingWorkoutsAndAddsEmptyRouteColumns() throws {
        let queue = try DatabaseQueue()
        let migrator = WhoopStore.makeMigrator()
        try migrator.migrate(queue, upTo: "v50-garmin-activity-peak-total-energy")
        try queue.write { db in
            try db.execute(sql: """
                INSERT INTO workout (deviceId, startTs, endTs, sport, source, steps)
                VALUES ('my-whoop', 100, 700, 'Running', 'manual', 42)
                """)
        }
        try migrator.migrate(queue)
        try queue.read { db in
            let row = try XCTUnwrap(Row.fetchOne(db, sql: "SELECT * FROM workout"))
            XCTAssertEqual(row["steps"] as Int, 42)
            XCTAssertNil(row["routePolyline"] as String?)
            XCTAssertNil(row["routePointsJSON"] as String?)
        }
    }

    func testRouteSurvivesAnUpsertOfItsRow() async throws {
        let store = try await WhoopStore.inMemory()
        try await store.upsertWorkouts([workout(100, "Running")], deviceId: "my-whoop")
        try await store.setWorkoutRoutes([StoredRoute(startTs: 100, sport: "Running", polyline: "abc",
                                                      pointsJSON: "[]")])
        try await store.upsertWorkouts([workout(100, "Running")], deviceId: "my-whoop")
        let route = try await store.workoutRoute(startTs: 100, sport: "Running")
        XCTAssertEqual(route?.polyline, "abc")
        XCTAssertEqual(route?.pointsJSON, "[]")
    }

    func testRoutesWithoutAccuracyTakeNoPlaceAmongMeasuredRoutes() async throws {
        let store = try await WhoopStore.inMemory()
        try await store.upsertWorkouts([workout(100, "Running"), workout(300, "Running")], deviceId: "my-whoop")
        let measured = #"[{"accuracyM":3,"lat":1,"lon":2,"tMs":1}]"#
        let downloaded = #"[{"accuracyM":-1,"lat":1,"lon":2,"tMs":1}]"#
        // One matched and one unmatched route of each kind, the downloaded ones newer.
        try await store.setWorkoutRoutes([(100, measured), (200, measured), (300, downloaded), (400, downloaded)]
            .map { StoredRoute(startTs: $0.0, sport: "Running", polyline: "p", pointsJSON: $0.1) })
        let routes = try await store.measuredRoutes(limit: 2)
        XCTAssertEqual(routes.map(\.startTs), [200, 100])
    }

    func testLegacyValuesMoveIntoTheTables() async throws {
        let store = try await WhoopStore.inMemory()
        try await store.upsertWorkouts([workout(100, "Running")], deviceId: "my-whoop")
        let routes: [String: Any] = [
            "100|Running": ["polyline": "matched", "distanceM": 10.0],
            "555|Cycling": ["polyline": "orphan", "distanceM": 20.0],
        ]
        defaults.set(try JSONSerialization.data(withJSONObject: routes), forKey: UserDataMigration.routesKey)
        defaults.set(Data("[1]".utf8), forKey: UserDataMigration.routePointsPrefix + "100|Running")
        defaults.set(["10:20", "bad"], forKey: UserDataMigration.dismissedSleepKey)
        defaults.set(["30:40"], forKey: UserDataMigration.dismissedWorkoutKey)
        defaults.set(["50:60"], forKey: UserDataMigration.dismissedSuggestionKey)
        // `Date` as JSONEncoder writes it: seconds since 2001.
        defaults.set(Data(#"[{"id":"00000000-0000-0000-0000-000000000001","at":0,"mg":80}]"#.utf8),
                     forKey: UserDataMigration.caffeineKey)
        defaults.set(Data(#"[{"id":"00000000-0000-0000-0000-000000000002","amountMl":237,"loggedAt":1}]"#.utf8),
                     forKey: UserDataMigration.hydrationPrefix + "2026-01-02")
        defaults.set([1000.5, 2000.0], forKey: UserDataMigration.momentsKey)
        defaults.set([3000.0], forKey: UserDataMigration.sleepMarksKey)

        try UserDataMigration.run(store: store, defaults: defaults)

        let matched = try await store.workoutRoute(startTs: 100, sport: "Running")
        XCTAssertEqual(matched?.polyline, "matched")
        XCTAssertEqual(matched?.pointsJSON, "[1]")
        let orphan = try await store.workoutRoute(startTs: 555, sport: "Cycling")
        XCTAssertEqual(orphan?.polyline, "orphan")
        let sleeps = try await store.dismissedSleepTokens()
        let bouts = try await store.dismissedWorkoutTokens()
        let suggestions = try await store.dismissedSuggestionTokens()
        XCTAssertEqual(sleeps, ["10:20"])
        XCTAssertEqual(bouts, ["30:40"])
        XCTAssertEqual(suggestions, ["50:60"])
        let caffeine = try await store.caffeineIntakes(since: 0)
        XCTAssertEqual(caffeine.map(\.ts), [978_307_200])
        XCTAssertEqual(caffeine.first?.mg, 80)
        let drinks = try await store.hydrationRows(day: "2026-01-02")
        XCTAssertEqual(drinks.map(\.amountMl), [237])
        let moments = try await store.marks(.moment)
        let sleepMarks = try await store.marks(.sleepMark)
        XCTAssertEqual(moments, [1000, 2000])
        XCTAssertEqual(sleepMarks, [3000])
        let leftover = defaults.persistentDomain(forName: suiteName) ?? [:]
        XCTAssertTrue(leftover.isEmpty, "every migrated key is removed: \(leftover.keys.sorted())")
    }

    func testAnUnmatchedRouteAttachesOnceItsWorkoutExists() async throws {
        let store = try await WhoopStore.inMemory()
        try await store.setWorkoutRoutes([StoredRoute(startTs: 9, sport: "Hiking", polyline: "p", pointsJSON: nil)])
        try await store.upsertWorkouts([workout(9, "Hiking")], deviceId: "my-whoop")
        try UserDataMigration.run(store: store, defaults: defaults)
        let (column, orphans) = try await store.registryWriter.read { db in
            (try String.fetchOne(db, sql: "SELECT routePolyline FROM workout"),
             try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM unmatchedRoute"))
        }
        XCTAssertEqual(column, "p")
        XCTAssertEqual(orphans, 0)
    }

    func testUnreadableLegacyValuesKeepTheirKeys() async throws {
        let store = try await WhoopStore.inMemory()
        defaults.set(Data("not json".utf8), forKey: UserDataMigration.caffeineKey)
        defaults.set(Data("not json".utf8), forKey: UserDataMigration.routesKey)
        try UserDataMigration.run(store: store, defaults: defaults)
        XCTAssertNotNil(defaults.data(forKey: UserDataMigration.caffeineKey))
        XCTAssertNotNil(defaults.data(forKey: UserDataMigration.routesKey))
    }

    func testDismissedSuggestionsPrune() async throws {
        let store = try await WhoopStore.inMemory()
        try await store.addDismissedSuggestion(startTs: 1, endTs: 5, cutoffTs: 0, keep: 2)
        try await store.addDismissedSuggestion(startTs: 2, endTs: 100, cutoffTs: 10, keep: 2)
        try await store.addDismissedSuggestion(startTs: 3, endTs: 200, cutoffTs: 10, keep: 2)
        try await store.addDismissedSuggestion(startTs: 4, endTs: 300, cutoffTs: 10, keep: 2)
        let tokens = try await store.dismissedSuggestionTokens()
        XCTAssertEqual(tokens, ["3:200", "4:300"])
    }

    private func add(_ store: WhoopStore, _ id: String, _ ml: Int) async throws {
        try await store.addHydrationRow(HydrationRow(id: id, day: "d", ts: 1, amountMl: ml),
                                        totalDeviceId: "hydration", totalKey: "hydration")
    }

    private func dayTotal(_ store: WhoopStore) async throws -> Double? {
        try await store.metricSeries(deviceId: "hydration", key: "hydration", from: "d", to: "d").first?.value
    }

    func testConcurrentDrinksAreAllKept() async throws {
        let store = try await WhoopStore.inMemory()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 1...20 { group.addTask { try await self.add(store, "\(i)", 10) } }
            try await group.waitForAll()
        }
        let rows = try await store.hydrationRows(day: "d")
        let total = try await dayTotal(store)
        XCTAssertEqual(rows.count, 20)
        XCTAssertEqual(total, 200)
    }

    func testEditingAndDeletingADrinkRederivesTheDayTotal() async throws {
        let store = try await WhoopStore.inMemory()
        try await add(store, "a", 30)
        try await add(store, "b", 500)
        try await add(store, "zero", 0)
        try await store.setHydrationAmount(id: "a", day: "d", amountMl: 250,
                                           totalDeviceId: "hydration", totalKey: "hydration")
        let edited = try await dayTotal(store)
        XCTAssertEqual(edited, 750)
        try await store.setHydrationAmount(id: "b", day: "d", amountMl: 0,
                                           totalDeviceId: "hydration", totalKey: "hydration")
        let rows = try await store.hydrationRows(day: "d")
        let deleted = try await dayTotal(store)
        XCTAssertEqual(rows.map(\.id), ["a"])
        XCTAssertEqual(deleted, 250)
    }

    func testAnUnknownDrinkLeavesABankedTotalAlone() async throws {
        let store = try await WhoopStore.inMemory()
        // A total banked before drinks had rows of their own.
        try await store.upsertMetricSeries([MetricPoint(day: "d", key: "hydration", value: 400)],
                                           deviceId: "hydration")
        try await store.setHydrationAmount(id: "gone", day: "d", amountMl: 0,
                                           totalDeviceId: "hydration", totalKey: "hydration")
        let untouched = try await dayTotal(store)
        XCTAssertEqual(untouched, 400)
        try await add(store, "a", 100)
        let added = try await dayTotal(store)
        XCTAssertEqual(added, 500)
    }

    func testAnUnreadableRouteEntryDoesNotRedoTheOthers() async throws {
        let store = try await WhoopStore.inMemory()
        let routes: [String: Any] = ["555|Cycling": ["polyline": "orphan"], "bad": ["polyline": "x"]]
        defaults.set(try JSONSerialization.data(withJSONObject: routes), forKey: UserDataMigration.routesKey)
        defaults.set(Data("[1]".utf8), forKey: UserDataMigration.routePointsPrefix + "555|Cycling")

        try UserDataMigration.run(store: store, defaults: defaults)
        try UserDataMigration.run(store: store, defaults: defaults)
        let route = try await store.workoutRoute(startTs: 555, sport: "Cycling")
        XCTAssertEqual(route?.pointsJSON, "[1]")

        // A route the user has since deleted does not come back.
        try await store.removeUnmatchedRoute(startTs: 555, sport: "Cycling")
        try UserDataMigration.run(store: store, defaults: defaults)
        let gone = try await store.workoutRoute(startTs: 555, sport: "Cycling")
        XCTAssertNil(gone)
        let kept = try XCTUnwrap(defaults.data(forKey: UserDataMigration.routesKey))
        let map = try XCTUnwrap(JSONSerialization.jsonObject(with: kept) as? [String: Any])
        XCTAssertEqual(Array(map.keys), ["bad"])
    }

    func testALegacyRouteNeverOverwritesStoredMeasurements() async throws {
        let store = try await WhoopStore.inMemory()
        try await store.setWorkoutRoutes([StoredRoute(startTs: 5, sport: "Running", polyline: "p",
                                                      pointsJSON: "[9]")])
        defaults.set(try JSONSerialization.data(withJSONObject: ["5|Running": ["polyline": "p"]]),
                     forKey: UserDataMigration.routesKey)
        try UserDataMigration.run(store: store, defaults: defaults)
        let route = try await store.workoutRoute(startTs: 5, sport: "Running")
        XCTAssertEqual(route?.pointsJSON, "[9]")
    }

    func testInlinePointsAreCarriedOver() async throws {
        let store = try await WhoopStore.inMemory()
        let point: [String: Any] = ["lat": 1.5, "lon": 2.5, "accuracyM": 3.0, "tMs": 1_700_000_000_123]
        defaults.set(try JSONSerialization.data(withJSONObject:
                        ["7|Running": ["polyline": "p", "distanceM": 1.0, "points": [point]]]),
                     forKey: UserDataMigration.routesKey)
        try UserDataMigration.run(store: store, defaults: defaults)
        let route = try await store.workoutRoute(startTs: 7, sport: "Running")
        let json = try XCTUnwrap(route?.pointsJSON)
        let decoded = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [[String: Double]])
        XCTAssertEqual(decoded, [["lat": 1.5, "lon": 2.5, "accuracyM": 3.0, "tMs": 1_700_000_000_123]])
    }

    func testTheLongerOfTwoDismissalsWithOneStartIsKept() async throws {
        let store = try await WhoopStore.inMemory()
        defaults.set(["10:20", "10:90", "10:50"], forKey: UserDataMigration.dismissedSleepKey)
        defaults.set(["30:90", "30:40"], forKey: UserDataMigration.dismissedWorkoutKey)
        try UserDataMigration.run(store: store, defaults: defaults)
        let sleeps = try await store.dismissedSleepTokens()
        let bouts = try await store.dismissedWorkoutTokens()
        XCTAssertEqual(sleeps, ["10:90"])
        XCTAssertEqual(bouts, ["30:90"])
    }
}
