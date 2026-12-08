import XCTest
import GarminCloud
import WhoopProtocol
import WhoopStore
@testable import Strand

@MainActor
final class GarminCloudDetailTests: XCTestCase {
    private let t0 = 1_790_000_000
    private let cloudId = "garmin-cloud"

    private func activity(_ id: Int64 = 1, start: Int, type: String = "running") -> GarminActivity {
        GarminActivity(id: id, typeKey: type, startTs: start, startLocal: nil, durationS: 1800, elapsedS: 1800,
                       distanceM: 5000, avgHr: 150, maxHr: 172, calories: 400, aerobicTE: nil,
                       anaerobicTE: nil, vo2max: nil)
    }

    private func detail(start: Int, gps: Bool = true) -> GarminActivityDetail {
        GarminActivityDetail(
            summary: GarminActivitySummary(ascentM: 31, descentM: 29),
            series: [GarminActivityPoint(ts: start, hr: 140, speedMps: 2.5, cadence: 166, elevationM: 12),
                     GarminActivityPoint(ts: start + 60, hr: 150, speedMps: 2.8, cadence: 170, elevationM: 14)],
            track: gps ? [GarminTrackPoint(lat: 10.5, lon: 106.5, elevationM: 12, tMs: Int64(start) * 1000),
                          GarminTrackPoint(lat: 10.51, lon: 106.51, tMs: Int64(start + 60) * 1000)] : [],
            laps: [GarminLap(startTs: start, durationS: 900, distanceM: 2500, avgHr: 145),
                   GarminLap(startTs: start + 900, durationS: 900, distanceM: 2500)])
    }

    private func strapRow(_ start: Int, source: String = "my-whoop") -> WorkoutRow {
        WorkoutRow(startTs: start, endTs: start + 1800, sport: "Running", source: source, durationS: 1800,
                   energyKcal: 333, avgHr: nil, maxHr: nil, strain: 40, distanceM: nil, zonesJSON: nil,
                   notes: nil, steps: nil)
    }

    private func importList(_ activities: [GarminActivity], into store: WhoopStore) async throws {
        _ = try await GarminCloudWriter.persist(activities: activities, vo2: [], into: store)
    }

    private func samples(_ store: WhoopStore, _ kind: DeviceMetricKind) async throws -> [Double] {
        try await store.deviceMetricSamples(deviceId: cloudId, kind: kind, from: 0, to: Int.max / 2).map(\.value)
    }

    func testDetailsStoreRouteSeriesAndLapsAndWritingAgainChangesNothing() async throws {
        let store = try await WhoopStore.inMemory()
        let a = activity(start: t0)
        try await importList([a], into: store)
        try await GarminCloudDetailSync.persist(detail(start: t0), of: a, into: store)

        let stored = try await store.workoutRoute(startTs: t0, sport: "Running")
        let route = WorkoutRoute(stored: try XCTUnwrap(stored))
        XCTAssertEqual(route.points?.map(\.eleM), [12, nil])
        XCTAssertEqual(route.points?.map(\.accuracyM), [-1, -1])
        XCTAssertFalse(route.hasExportableMeasurements)
        let found = await GarminCloudActivityDetails.covering(from: t0, to: t0 + 1800, in: store)
        let details = try XCTUnwrap(found)
        XCTAssertEqual(details.laps, detail(start: t0).laps)
        XCTAssertEqual(details.ascentM, 31)
        let hr = try await samples(store, .activityHrBpm)
        XCTAssertEqual(hr, [140, 150])
        let strapHr = try await store.hrSamples(deviceId: cloudId, from: 0, to: Int.max / 2, limit: 10)
        XCTAssertTrue(strapHr.isEmpty, "the cloud trace feeds no score")

        try await GarminCloudDetailSync.persist(detail(start: t0), of: a, into: store)
        let again = try await samples(store, .activityHrBpm)
        XCTAssertEqual(again, hr)
        let events = try await store.events(deviceId: cloudId, from: 0, to: Int.max / 2, limit: 10)
        XCTAssertEqual(events.count, 1)
        let rows = try await store.workouts(deviceId: cloudId, from: 0, to: Int.max / 2, limit: 10)
        XCTAssertEqual(rows.count, 1)
    }

    func testIndoorActivityStoresNoRoute() async throws {
        let store = try await WhoopStore.inMemory()
        let a = activity(start: t0)
        try await importList([a], into: store)
        try await GarminCloudDetailSync.persist(detail(start: t0, gps: false), of: a, into: store)
        let route = try await store.workoutRoute(startTs: t0, sport: "Running")
        XCTAssertNil(route)
        let cadence = try await samples(store, .cadence)
        XCTAssertEqual(cadence, [166, 170])
    }

    func testRouteFillsAMatchedRowWithoutOneAndNeverReplacesOne() async throws {
        let store = try await WhoopStore.inMemory()
        try await store.upsertWorkouts([strapRow(t0 + 60)], deviceId: "my-whoop")
        try await store.upsertWorkouts([strapRow(t0 + 30, source: "garmin-0A1B")], deviceId: "garmin-0A1B")
        let watchRoute = StoredRoute(startTs: t0 + 30, sport: "Running", polyline: "watch", pointsJSON: nil)
        try await store.setWorkoutRoutes([watchRoute])
        let a = activity(start: t0)
        try await importList([a], into: store)
        try await GarminCloudDetailSync.persist(detail(start: t0), of: a, into: store)

        let strap = try await store.workoutRoute(startTs: t0 + 60, sport: "Running")
        XCTAssertEqual(strap?.polyline, GarminCloudDetailSync.route(detail(start: t0).track)?.polyline)
        let watch = try await store.workoutRoute(startTs: t0 + 30, sport: "Running")
        XCTAssertEqual(watch, watchRoute)
    }

    func testRouteMovesWhenAnotherSourceReplacesTheCloudRowOrGarminRetimesIt() async throws {
        let store = try await WhoopStore.inMemory()
        let a = activity(start: t0)
        try await importList([a], into: store)
        try await GarminCloudDetailSync.persist(detail(start: t0), of: a, into: store)
        let original = try await store.workoutRoute(startTs: t0, sport: "Running")

        try await importList([activity(start: t0 + 120)], into: store)
        let retimed = try await store.workoutRoute(startTs: t0 + 120, sport: "Running")
        XCTAssertEqual(retimed?.polyline, original?.polyline)

        try await store.upsertWorkouts([strapRow(t0 + 180)], deviceId: "my-whoop")
        try await importList([activity(start: t0 + 120)], into: store)
        let cloud = try await store.workouts(deviceId: cloudId, from: 0, to: Int.max / 2, limit: 10)
        XCTAssertTrue(cloud.isEmpty)
        let moved = try await store.workoutRoute(startTs: t0 + 180, sport: "Running")
        XCTAssertEqual(moved?.polyline, original?.polyline)
    }

    func testBudgetNewestFirstThenTheRestAndEachOnlyOnce() async throws {
        let store = try await WhoopStore.inMemory()
        let activities = (0..<5).map { activity(Int64($0), start: t0 + $0 * 10_000) }
        try await importList(activities, into: store)
        var asked: [Int64] = []
        func run() async throws -> GarminCloudDetailSync.Outcome {
            try await GarminCloudDetailSync.run(activities, into: store, budget: 2) { id in
                asked.append(id)
                return GarminActivityDetail()
            }
        }
        let first = try await run()
        XCTAssertEqual(asked, [4, 3])
        XCTAssertEqual(first.pendingSince, t0)
        _ = try await run()
        let third = try await run()
        XCTAssertEqual(asked, [4, 3, 2, 1, 0])
        XCTAssertEqual(third.pendingSince, 0)
        let fourth = try await run()
        XCTAssertEqual(fourth.fetched, 0)
        XCTAssertEqual(asked.count, 5)
    }

    func testRateLimitStopsGoneIsMarkedOtherFailuresRetryAndSignOutThrows() async throws {
        let store = try await WhoopStore.inMemory()
        let activities = (0..<4).map { activity(Int64($0), start: t0 + $0 * 10_000) }
        var asked: [Int64] = []
        let limited = try await GarminCloudDetailSync.run(activities, into: store) { id in
            asked.append(id)
            if id == 3 { throw GarminCloudError.http(404) }
            if id == 2 { throw GarminCloudError.http(500) }
            throw GarminCloudError.rateLimited
        }
        XCTAssertEqual(asked, [3, 2, 1])
        XCTAssertEqual(limited.fetched, 1, "the activity gone at Garmin is settled")
        XCTAssertEqual(limited.error as? GarminCloudError, .rateLimited)
        XCTAssertEqual(limited.pendingSince, t0)

        asked = []
        _ = try await GarminCloudDetailSync.run(activities, into: store) { id in
            asked.append(id)
            return GarminActivityDetail()
        }
        XCTAssertEqual(asked, [2, 1, 0])

        do {
            _ = try await GarminCloudDetailSync.run([activity(9, start: t0)], into: store) { _ in
                throw GarminCloudError.notSignedIn
            }
            XCTFail("a lost session must reach the caller")
        } catch GarminCloudError.notSignedIn {}
    }

    func testListReachesBackForWaitingActivitiesOnly() async throws {
        let store = try await WhoopStore.inMemory()
        let now = Date(timeIntervalSince1970: TimeInterval(t0))
        func day(_ ts: Int) -> String { Repository.localDayKey(Date(timeIntervalSince1970: TimeInterval(ts))) }

        let fresh = try await GarminCloudDetailSync.listFrom(store: store, now: now)
        XCTAssertEqual(fresh, day(t0 - 91 * 86_400))
        try await importList([activity(start: t0 - 200 * 86_400)], into: store)
        let old = try await GarminCloudDetailSync.listFrom(store: store, now: now)
        XCTAssertEqual(old, day(t0 - 201 * 86_400))
        try await store.setCursor(GarminCloudDetailSync.pendingCursor, t0 - 30 * 86_400)
        let waiting = try await GarminCloudDetailSync.listFrom(store: store, now: now)
        XCTAssertEqual(waiting, day(t0 - 31 * 86_400))
        try await store.setCursor(GarminCloudDetailSync.pendingCursor, 0)
        let none = try await GarminCloudDetailSync.listFrom(store: store, now: now)
        XCTAssertNil(none)
    }

    func testDetailsOfAnUnrelatedSessionAreNotShown() async throws {
        let store = try await WhoopStore.inMemory()
        let a = activity(start: t0)
        try await GarminCloudDetailSync.persist(detail(start: t0), of: a, into: store)
        let later = await GarminCloudActivityDetails.covering(from: t0 + 1700, to: t0 + 5000, in: store)
        XCTAssertNil(later)
        let shifted = await GarminCloudActivityDetails.covering(from: t0 + 300, to: t0 + 2000, in: store)
        XCTAssertEqual(shifted?.activityId, 1)
        let walkInside = await GarminCloudActivityDetails.covering(from: t0 + 300, to: t0 + 900, in: store)
        XCTAssertNil(walkInside)
        let rideAround = await GarminCloudActivityDetails.covering(from: t0 - 3600, to: t0 + 3600, in: store)
        XCTAssertNil(rideAround)
    }

    func testSummaryFillsOnlyWhatARecordedRowIsMissing() async throws {
        let store = try await WhoopStore.inMemory()
        try await store.upsertWorkouts([strapRow(t0)], deviceId: "my-whoop")
        var d = GarminActivityDetail()
        d.summary = GarminActivitySummary(avgHr: 145, calories: 999)
        try await GarminCloudDetailSync.persist(d, of: activity(start: t0), into: store)
        let rows = try await store.workouts(deviceId: "my-whoop", from: 0, to: Int.max / 2, limit: 10)
        XCTAssertEqual(rows.map(\.energyKcal), [333])
        XCTAssertEqual(rows.map(\.avgHr), [145])
    }

    func testSummaryTrainingEffectIsStampedLikeTheListAndNeverTwice() async throws {
        let store = try await WhoopStore.inMemory()
        try await store.upsertWorkouts([strapRow(t0 + 60)], deviceId: "my-whoop")
        var d = GarminActivityDetail()
        d.summary = GarminActivitySummary(aerobicTE: 3.4)
        func stored() async throws -> [DeviceMetricSample] {
            try await store.deviceMetricSamples(deviceId: cloudId, kind: .aerobicTrainingEffect,
                                                from: 0, to: Int.max / 2)
        }
        try await GarminCloudDetailSync.persist(d, of: activity(start: t0), into: store)
        let first = try await stored()
        XCTAssertEqual(first.map(\.ts), [t0 + 60])
        d.summary.aerobicTE = 3.5
        try await GarminCloudDetailSync.persist(d, of: activity(start: t0), into: store)
        let again = try await stored()
        XCTAssertEqual(again.map(\.value), [3.4])
    }

    func testAnActivityFailingInThreeSyncsIsSettledEmpty() async throws {
        let store = try await WhoopStore.inMemory()
        var failure: Error = GarminCloudError.rateLimited
        var asked = 0
        func run() async throws -> GarminCloudDetailSync.Outcome {
            try await GarminCloudDetailSync.run([activity(start: t0)], into: store) { _ in
                asked += 1
                let waiting = try await store.cursor(GarminCloudDetailSync.pendingCursor)
                XCTAssertEqual(waiting, t0, "recorded before fetching")
                throw failure
            }
        }
        for error in [GarminCloudError.rateLimited as Error, URLError(.timedOut), CancellationError()] {
            failure = error
            for _ in 0..<3 {
                let outcome = try await run()
                XCTAssertEqual(outcome.pendingSince, t0)
            }
        }
        for (error, pending) in [(GarminCloudError.http(403), t0), (.invalidResponse, t0), (.http(500), 0)] {
            failure = error
            let outcome = try await run()
            XCTAssertEqual(outcome.pendingSince, pending)
        }
        let settled = asked
        _ = try await GarminCloudDetailSync.run([activity(start: t0)], into: store) { _ in
            XCTFail("a settled activity is not asked for again")
            return GarminActivityDetail()
        }
        XCTAssertEqual(asked, settled)
    }

    func testAnActivityListedTwiceTakesOneBudgetSlot() async throws {
        let store = try await WhoopStore.inMemory()
        let newer = activity(2, start: t0 + 10_000)
        var asked: [Int64] = []
        _ = try await GarminCloudDetailSync.run([newer, newer, activity(1, start: t0)], into: store, budget: 2) {
            asked.append($0)
            return GarminActivityDetail()
        }
        XCTAssertEqual(asked, [2, 1])
    }

    func testFirstListReachesActivitiesThatLeftNoCloudRow() async throws {
        let store = try await WhoopStore.inMemory()
        let now = Date(timeIntervalSince1970: TimeInterval(t0))
        func day(_ ts: Int) -> String { Repository.localDayKey(Date(timeIntervalSince1970: TimeInterval(ts))) }
        let effect = DeviceMetricSample(ts: t0 - 150 * 86_400, kind: .anaerobicTrainingEffect, value: 1,
                                        source: "garmin-connect")
        _ = try await store.insert(Streams(deviceMetric: [effect]), deviceId: cloudId)
        let byEffect = try await GarminCloudDetailSync.listFrom(store: store, now: now)
        XCTAssertEqual(byEffect, day(t0 - 151 * 86_400))
        try await store.upsertMetricSeries([MetricPoint(day: day(t0 - 300 * 86_400), key: "vo2max", value: 50)],
                                           deviceId: cloudId)
        let byVo2 = try await GarminCloudDetailSync.listFrom(store: store, now: now)
        XCTAssertEqual(byVo2, day(t0 - 300 * 86_400))
    }

    func testAPositionWithoutATimeKeepsEveryPoint() {
        let route = GarminCloudDetailSync.route([GarminTrackPoint(lat: 10.5, lon: 106.5, tMs: 5),
                                                 GarminTrackPoint(lat: 10.51, lon: 106.51)])
        XCTAssertEqual(route?.points?.map(\.tMs), [5, 0])
    }
}
