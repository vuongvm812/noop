import XCTest
import GarminCloud
import WhoopProtocol
import WhoopStore
@testable import Strand

@MainActor
final class GarminCloudTests: XCTestCase {
    private let t0 = 1_790_000_000

    private func activity(_ id: Int64 = 1, type: String = "running", start: Int, duration: Double = 1800,
                          te: Double? = 3.1) -> GarminActivity {
        GarminActivity(id: id, typeKey: type, startTs: start, startLocal: nil, durationS: duration,
                       elapsedS: duration, distanceM: 5000, avgHr: 150, maxHr: 172, calories: 400,
                       aerobicTE: te, anaerobicTE: nil, vo2max: nil)
    }

    private func stored(_ store: WhoopStore, _ id: String) async throws -> [WorkoutRow] {
        try await store.workouts(deviceId: id, from: 0, to: Int.max / 2, limit: 100)
    }

    private func whoopRow(_ start: Int, sport: String = "Running", source: String = "my-whoop") -> WorkoutRow {
        WorkoutRow(startTs: start, endTs: start + 1800, sport: sport, source: source, durationS: 1800,
                   energyKcal: 333, avgHr: nil, maxHr: nil, strain: 40, distanceM: nil, zonesJSON: nil,
                   notes: nil, steps: nil)
    }

    func testOverlappingWorkoutsOfOtherSourcesAreFilledNotDuplicated() async throws {
        for (index, owner) in ["my-whoop", "garmin-0A1B", "garmin-import", "apple-health"].enumerated() {
            let store = try await WhoopStore.inMemory()
            try await store.upsertWorkouts([whoopRow(t0 + 60, source: owner)], deviceId: owner)
            let summary = try await GarminCloudWriter.persist(
                activities: [activity(Int64(index), start: t0)], vo2: [], into: store)
            XCTAssertEqual(summary.mergedWorkouts, 1, owner)
            XCTAssertEqual(summary.newWorkouts, 0, owner)
            let cloud = try await stored(store, "garmin-cloud")
            XCTAssertTrue(cloud.isEmpty, owner)
            let row = try await stored(store, owner)[0]
            XCTAssertEqual(row.energyKcal, 333, "a recorded value is kept")
            XCTAssertEqual(row.avgHr, 150, "a gap is filled")
            XCTAssertEqual(row.distanceM, 5000)
            XCTAssertEqual(row.source, owner)
            let te = try await store.deviceMetricSamples(deviceId: "garmin-cloud", kind: .aerobicTrainingEffect,
                                                         from: row.startTs, to: row.endTs)
            XCTAssertEqual(te.map(\.value), [3.1], owner)
        }
    }

    func testAnotherSourceArrivingAfterTheCloudRowLeavesOneWorkout() async throws {
        let store = try await WhoopStore.inMemory()
        let batch = [activity(3, start: t0)]
        _ = try await GarminCloudWriter.persist(activities: batch, vo2: [], into: store)
        try await store.upsertWorkouts([whoopRow(t0 + 60)], deviceId: "my-whoop")
        let before = try await stored(store, "garmin-cloud") + stored(store, "my-whoop")
        XCTAssertEqual(MetricSnapshotLoader.dropMatchedCloudRows(before).map(\.source), ["my-whoop"])

        let merge = try await GarminCloudWriter.persist(activities: batch, vo2: [], into: store)
        XCTAssertEqual(merge, GarminCloudSummary(mergedWorkouts: 1))
        let cloud = try await stored(store, "garmin-cloud")
        XCTAssertTrue(cloud.isEmpty)
        let strap = try await stored(store, "my-whoop")
        XCTAssertEqual(strap.map(\.avgHr), [150])
        XCTAssertEqual(strap.map(\.energyKcal), [333])

        let again = try await GarminCloudWriter.persist(activities: batch, vo2: [], into: store)
        XCTAssertFalse(again.storedAnything)
        let after = try await stored(store, "my-whoop")
        XCTAssertEqual(after, strap)
    }

    func testGarminTypeVariantsMatchThePlainSport() async throws {
        let store = try await WhoopStore.inMemory()
        try await store.upsertWorkouts([whoopRow(t0)], deviceId: "my-whoop")
        try await store.upsertWorkouts([whoopRow(t0 + 7200, sport: "Track_running", source: "garmin-import")],
                                       deviceId: "garmin-import")
        let summary = try await GarminCloudWriter.persist(
            activities: [activity(1, type: "track_running", start: t0),
                         activity(2, type: "track_running", start: t0 + 7200)], vo2: [], into: store)
        XCTAssertEqual(summary.mergedWorkouts, 2)
        XCTAssertEqual(summary.newWorkouts, 0)
        XCTAssertEqual(GarminCloudWriter.sport(typeKey: "gravel_cycling"), "Cycling")
        XCTAssertEqual(GarminCloudWriter.sport(typeKey: "casual_walking"), "Walking")
        XCTAssertEqual(GarminCloudWriter.sport(typeKey: "motorcycling"), "Motorcycling")
    }

    func testNonOverlappingActivityInsertsAndRefetchChangesNothing() async throws {
        let store = try await WhoopStore.inMemory()
        try await store.upsertWorkouts([whoopRow(t0 - 7200)], deviceId: "my-whoop")
        let batch = [activity(7, start: t0)]
        let first = try await GarminCloudWriter.persist(activities: batch, vo2: [], into: store)
        XCTAssertEqual(first.newWorkouts, 1)
        let second = try await GarminCloudWriter.persist(activities: batch, vo2: [], into: store)
        XCTAssertFalse(second.storedAnything)
        let cloud = try await stored(store, "garmin-cloud")
        XCTAssertEqual(cloud.map(\.source), ["garmin-cloud"])
        XCTAssertEqual(cloud.map(\.sport), ["Running"])
    }

    func testRetypedAndRetimedActivityReplacesItsOwnRow() async throws {
        let store = try await WhoopStore.inMemory()
        _ = try await GarminCloudWriter.persist(activities: [activity(9, start: t0)], vo2: [], into: store)
        let summary = try await GarminCloudWriter.persist(
            activities: [activity(9, type: "cycling", start: t0 + 30)], vo2: [], into: store)
        XCTAssertEqual(summary.updatedWorkouts, 1)
        let cloud = try await stored(store, "garmin-cloud")
        XCTAssertEqual(cloud.map(\.sport), ["Cycling"])
        XCTAssertEqual(cloud.map(\.startTs), [t0 + 30])
    }

    func testTwoUploadsOfOneSessionStoreOneRow() async throws {
        let store = try await WhoopStore.inMemory()
        let summary = try await GarminCloudWriter.persist(
            activities: [activity(1, start: t0), activity(2, start: t0 + 20)], vo2: [], into: store)
        XCTAssertEqual(summary.newWorkouts, 1)
        let cloud = try await stored(store, "garmin-cloud")
        XCTAssertEqual(cloud.count, 1)
    }

    func testDismissedDetectedBoutDoesNotSwallowTheActivity() async throws {
        let store = try await WhoopStore.inMemory()
        try await store.upsertWorkouts([whoopRow(t0, sport: "detected", source: "my-whoop-noop")],
                                       deviceId: "my-whoop-noop")
        let summary = try await GarminCloudWriter.persist(
            activities: [activity(start: t0, duration: 1800)].map { $0 }, vo2: [], into: store,
            dismissed: [(start: t0, end: t0 + 1800)])
        XCTAssertEqual(summary.newWorkouts, 1)
    }

    func testVo2maxPrecedenceIsWatchThenCloudThenExport() async throws {
        let store = try await WhoopStore.inMemory()
        let days = [GarminVo2maxDay(day: "2026-10-01", running: 50, cycling: 60),
                    GarminVo2maxDay(day: "2026-10-02", running: nil, cycling: 55),
                    GarminVo2maxDay(day: "2026-10-03", running: 51, cycling: nil)]
        let first = try await GarminCloudWriter.persist(activities: [], vo2: days, into: store)
        XCTAssertEqual(first.vo2Days, 3)
        let again = try await GarminCloudWriter.persist(activities: [], vo2: days, into: store)
        XCTAssertEqual(again.vo2Days, 0)
        try await store.upsertMetricSeries([MetricPoint(day: "2026-10-01", key: "vo2max", value: 48)],
                                           deviceId: "garmin-watch1")
        try await store.upsertMetricSeries([MetricPoint(day: "2026-10-02", key: "vo2max", value: 40),
                                            MetricPoint(day: "2026-09-30", key: "vo2max", value: 41)],
                                           deviceId: "garmin-import")
        let merged = await IntelligenceEngine.garminVo2maxPoints(store: store, watchId: "garmin-watch1",
                                                                 to: "2026-10-31")
        XCTAssertEqual(merged.map(\.value), [41, 48, 55, 51])
        let cloudId = await IntelligenceEngine.garminCloudVo2SourceId(store: store)
        XCTAssertEqual(cloudId, "garmin-cloud")
        let noWatch = await IntelligenceEngine.garminVo2maxPoints(store: store, watchId: "garmin-cloud",
                                                                  to: "2026-10-31")
        XCTAssertEqual(noWatch.map(\.value), [41, 50, 55, 51])
    }

    func testCloudRowsAreGarminButReadTheStrapTrace() {
        XCTAssertEqual(WorkoutSource.classify("garmin-cloud"), .garmin)
        XCTAssertEqual(Repository.workoutHrDeviceIds(source: "garmin-cloud", activeStrapId: "my-whoop",
                                                     importedIds: ["my-whoop"]), ["my-whoop"])
    }

    func testStartDayBackfillsThenOverlaps() {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = .current
        let now = utc.date(from: DateComponents(year: 2026, month: 12, day: 8, hour: 12))!
        XCTAssertEqual(GarminCloudSync.startDay(lastFetched: nil, now: now, calendar: utc), "2026-09-09")
        XCTAssertEqual(GarminCloudSync.startDay(lastFetched: "2026-12-05", now: now, calendar: utc), "2026-11-28")
        // A second sync the same morning overlaps from today; it does not backfill again.
        let morning = utc.date(from: DateComponents(year: 2026, month: 12, day: 8, hour: 9))!
        XCTAssertEqual(GarminCloudSync.startDay(lastFetched: "2026-12-08", now: morning, calendar: utc), "2026-12-01")
    }

    func testManualSyncPullsGarminConnectOnlyWhenSignedIn() {
        XCTAssertEqual(ManualSync.jobs(source: .none, hasInactiveGarminWatch: false, canImportAppleHealth: false,
                                       canPullGarminCloud: true), [.garminCloud])
        XCTAssertEqual(ManualSync.jobs(source: .none, hasInactiveGarminWatch: false, canImportAppleHealth: false), [])
    }
}
