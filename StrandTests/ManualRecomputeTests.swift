import XCTest
import Foundation
import StrandAnalytics
import WhoopProtocol
import WhoopStore
@testable import Strand

/// What a manual sync's recompute does over a store where nothing moved. All data is synthetic.
@MainActor
final class ManualRecomputeTests: XCTestCase {
    private let canonical = "my-whoop"
    private let calendar = Calendar.current

    private func midnight(daysAgo: Int) -> Int {
        let today = calendar.startOfDay(for: Date())
        return Int(calendar.date(byAdding: .day, value: -daysAgo, to: today)!.timeIntervalSince1970)
    }

    private func makeStore() async throws -> (WhoopStore, Repository) {
        let store = try await WhoopStore.inMemory()
        try await store.upsertDevice(id: canonical, mac: nil, name: "WHOOP")
        for ago in 1...3 {
            let start = midnight(daysAgo: ago)
            let hr = stride(from: start, to: start + 20 * 3_600, by: 60).map { HRSample(ts: $0, bpm: 60 + ($0 / 60) % 20) }
            try await store.insert(Streams(hr: hr), deviceId: canonical)
        }
        let repo = Repository(deviceId: canonical)
        repo.setStoreForTesting(store)
        return (store, repo)
    }

    func testANoNewDataRecomputeReusesEveryNightAndPublishesNothing() async throws {
        let (_, repo) = try await makeStore()
        let engine = IntelligenceEngine(repo: repo, profile: ProfileStore(), deviceId: canonical)
        var cacheLines: [String] = []
        engine.diagnosticSink = { line, _ in
            if line.hasPrefix("analyzeRecent dayCache") { cacheLines.append(line) }
        }
        // The first pass banks the history the pass-wide config is learned from; the second settles on it.
        for _ in 0..<2 { await engine.analyzeRecent(force: true, publishes: false) }
        await repo.publishManualRecompute()
        let seq = repo.refreshSeq
        cacheLines = []

        await engine.analyzeRecent(force: true, skipIfUnchanged: false, triggerLabel: "manual", publishes: false)
        XCTAssertEqual(repo.refreshSeq, seq, "the pass left the reload to its caller")
        await repo.publishManualRecompute()

        XCTAssertEqual(repo.refreshSeq, seq, "nothing moved, so no screen reloads")
        XCTAssertNotNil(repo.lastManualRecomputeAt)
        let line = try XCTUnwrap(cacheLines.first)
        XCTAssertNotNil(line.range(of: #"reused=([1-9]\d*)/\1 "#, options: .regularExpression), line)
    }

    func testAPublishThatChangesTheCachesStillBumpsOnce() async throws {
        let (store, repo) = try await makeStore()
        await repo.refresh()
        let seq = repo.refreshSeq
        try await store.upsertDailyMetrics([DailyMetric(
            day: WeeklyDigestLoader.dayKey(midnight(daysAgo: 1), calendar), totalSleepMin: 420, efficiency: 0.9,
            deepMin: 80, remMin: 90, lightMin: 250, disturbances: 1, restingHr: 52, avgHrv: 60, recovery: 70,
            strain: nil, exerciseCount: 0, spo2Pct: nil, skinTempDevC: nil, respRateBpm: nil, steps: nil,
            activeKcalEst: nil)], deviceId: canonical)

        await repo.publishManualRecompute()

        XCTAssertEqual(repo.refreshSeq, seq + 1)
    }

    func testAPublishAfterARefreshWithNothingNewDoesNotBump() async throws {
        let (_, repo) = try await makeStore()
        await repo.refresh()
        let seq = repo.refreshSeq

        await repo.publishManualRecompute()

        XCTAssertEqual(repo.refreshSeq, seq)
    }

    func testAChangeOutsideTheMergedCachesBumpsOnce() async throws {
        let (store, repo) = try await makeStore()
        await repo.refresh()
        var seq = repo.refreshSeq
        let start = midnight(daysAgo: 1) + 3_600

        try await store.insert(Streams(hr: [HRSample(ts: start + 1, bpm: 55)]), deviceId: canonical)
        await repo.refresh()
        XCTAssertEqual(repo.refreshSeq, seq, "raw heart rate is not in the merged caches")
        await repo.publishManualRecompute()
        XCTAssertEqual(repo.refreshSeq, seq + 1)
        await repo.publishManualRecompute()
        XCTAssertEqual(repo.refreshSeq, seq + 1)

        seq = repo.refreshSeq
        _ = try await store.upsertWorkouts([WorkoutRow(
            startTs: start, endTs: start + 1_800, sport: "Running", source: "manual", durationS: 1_800,
            energyKcal: nil, avgHr: 150, maxHr: 170, strain: nil, distanceM: nil, zonesJSON: nil, notes: nil,
            steps: nil)], deviceId: canonical)
        await repo.publishManualRecompute()
        XCTAssertEqual(repo.refreshSeq, seq + 1)
    }

    private func importedRun(avgHr: Int? = nil) -> WorkoutRow {
        let start = midnight(daysAgo: 1) + 3_600
        return WorkoutRow(startTs: start, endTs: start + 1_800, sport: "Running", source: "apple-health",
                          durationS: 1_800, energyKcal: nil, avgHr: avgHr, maxHr: nil, strain: nil,
                          distanceM: 5_000, zonesJSON: nil, notes: nil, steps: nil)
    }

    func testARefreshReloadsTheScreensForAWorkoutAlone() async throws {
        let (store, repo) = try await makeStore()
        await repo.refresh()
        let seq = repo.refreshSeq

        try await store.upsertWorkouts([importedRun()], deviceId: "apple-health")
        await repo.refresh()
        XCTAssertEqual(repo.refreshSeq, seq + 1)
        let shown = await repo.workoutRows()
        XCTAssertEqual(shown.map(\.source), ["apple-health"])

        // The next import rewrites the same row.
        try await store.upsertWorkouts([importedRun()], deviceId: "apple-health")
        await repo.refresh()
        await repo.publishManualRecompute()
        XCTAssertEqual(repo.refreshSeq, seq + 1, "an unchanged workout reloads nothing")
    }

    func testAnImportedWorkoutIsPublishedWithoutTheRecompute() async throws {
        let (store, repo) = try await makeStore()
        try await store.upsertWorkouts([importedRun()], deviceId: "apple-health")
        await repo.publishWorkoutsIfChanged()
        XCTAssertEqual(repo.refreshSeq, 0, "nothing is on screen before the first load")
        await repo.refresh()
        let seq = repo.refreshSeq

        await repo.publishWorkoutsIfChanged()
        XCTAssertEqual(repo.refreshSeq, seq, "the refresh already showed it")

        try await store.upsertWorkouts([importedRun(avgHr: 150)], deviceId: "apple-health")
        await repo.publishWorkoutsIfChanged()
        XCTAssertEqual(repo.refreshSeq, seq + 1)
        await repo.refresh()
        XCTAssertEqual(repo.refreshSeq, seq + 1, "told once")
    }

    func testAnUnchangedEditedNightIsNotRestagedAgain() async throws {
        let (store, repo) = try await makeStore()
        let start = midnight(daysAgo: 2) + 3_600, end = start + 6 * 3_600
        _ = try await store.upsertSleepSessions([CachedSleepSession(
            startTs: start, endTs: end, efficiency: 0.9, restingHr: 52, avgHrv: 60, stagesJSON: nil)],
            deviceId: canonical + "-noop")
        await repo.editSleepTimes(detectedStartTs: start, oldEndTs: end, storedStagesJSON: nil,
                                  newStartTs: start + 600, newEndTs: end)
        func restaged() -> Int { repo.loadFireCounts["restage", default: 0] }
        _ = await repo.selfHealEditedStages(from: start - 86_400, to: end + 86_400)
        let first = restaged()
        XCTAssertGreaterThan(first, 0)

        _ = await repo.selfHealEditedStages(from: start - 86_400, to: end + 86_400)
        XCTAssertEqual(restaged(), first, "same window over the same raw rows")

        try await store.insert(Streams(hr: [HRSample(ts: start + 901, bpm: 55)]), deviceId: canonical)
        _ = await repo.selfHealEditedStages(from: start - 86_400, to: end + 86_400)
        XCTAssertEqual(restaged(), first + 1)
    }

    func testTheWorkoutListIsReadAgainOnlyAfterAWrite() async throws {
        let (store, repo) = try await makeStore()
        func reads() -> Int { repo.loadFireCounts["workoutRows", default: 0] }
        _ = await repo.workoutRows()
        _ = await repo.workoutRows()
        XCTAssertEqual(reads(), 1)

        let start = midnight(daysAgo: 1) + 3_600
        _ = try await store.upsertWorkouts([WorkoutRow(
            startTs: start, endTs: start + 1_800, sport: "Running", source: "manual", durationS: 1_800,
            energyKcal: nil, avgHr: 150, maxHr: 170, strain: nil, distanceM: nil, zonesJSON: nil, notes: nil,
            steps: nil)], deviceId: canonical)
        let rows = await repo.workoutRows()
        XCTAssertEqual(reads(), 2)
        XCTAssertEqual(rows.count, 1)
    }

    func testTheRaceHistoryIsReplayedOnlyWhenItsInputsMove() async throws {
        let (store, repo) = try await makeStore()
        func workout(daysAgo: Int, metres: Double) -> WorkoutRow {
            let start = midnight(daysAgo: daysAgo) + 3_600
            return WorkoutRow(startTs: start, endTs: start + 1_800, sport: "Running", source: "manual",
                              durationS: 1_800, energyKcal: nil, avgHr: 160, maxHr: 175, strain: nil,
                              distanceM: metres, zonesJSON: nil, notes: nil, steps: nil)
        }
        _ = try await store.upsertWorkouts([workout(daysAgo: 3, metres: 6_000)], deviceId: canonical)
        let key = RacePredictor.historyKeys()[0]
        let day = WeeklyDigestLoader.dayKey(midnight(daysAgo: 1), calendar)
        let computed = canonical + "-noop"
        func storedValue() async throws -> Double? {
            try await store.metricSeries(deviceId: computed, key: key, from: day, to: day).first?.value
        }
        _ = await repo.racePredictions()
        let replayed = try await storedValue()
        XCTAssertNotNil(replayed)
        _ = try await store.upsertMetricSeries([MetricPoint(day: day, key: key, value: 1)], deviceId: computed)

        _ = await repo.racePredictions()
        let untouched = try await storedValue()
        XCTAssertEqual(untouched, 1, "same inputs, same day: no replay")

        _ = try await store.upsertWorkouts([workout(daysAgo: 2, metres: 7_000)], deviceId: canonical)
        _ = await repo.racePredictions()
        let moved = try await storedValue()
        XCTAssertNotEqual(moved, 1)
    }
}
