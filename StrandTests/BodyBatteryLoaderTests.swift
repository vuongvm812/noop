import XCTest
import Foundation
import SQLite3
import StrandAnalytics
import WhoopProtocol
import WhoopStore
@testable import Strand

/// `BodyBatteryLoader` against an in-memory store. All data is synthetic.
@MainActor
final class BodyBatteryLoaderTests: XCTestCase {
    private let canonical = "my-whoop"
    private let computed = "my-whoop-noop"
    private let calendar = Calendar.current
    private let keys = [BodyBatteryLoader.chargedKey, BodyBatteryLoader.drainedKey,
                        BodyBatteryLoader.endKey, BodyBatteryLoader.rechargeKey]

    private var worker = BodyBatteryWorker(ledgerKey: "test.bodyBattery.\(UUID().uuidString)")

    override func tearDown() async throws {
        await worker.reset()
    }

    private func makeStore() async throws -> (WhoopStore, Repository) {
        let store = try await WhoopStore.inMemory()
        try await store.upsertDevice(id: canonical, mac: nil, name: "WHOOP")
        let repo = Repository(deviceId: canonical)
        repo.setStoreForTesting(store)
        return (store, repo)
    }

    private func midnight(daysAgo: Int) -> Int {
        let today = calendar.startOfDay(for: Date())
        return Int(calendar.date(byAdding: .day, value: -daysAgo, to: today)!.timeIntervalSince1970)
    }

    private func key(daysAgo: Int) -> String { WeeklyDigestLoader.dayKey(midnight(daysAgo: daysAgo), calendar) }

    /// One sample a minute between two hours of the day.
    private func wear(_ store: WhoopStore, daysAgo: Int, hours: Range<Int>, id: String? = nil) async throws {
        let start = midnight(daysAgo: daysAgo)
        let samples = stride(from: start + hours.lowerBound * 3_600, to: start + hours.upperBound * 3_600, by: 60)
            .map { HRSample(ts: $0, bpm: 70 + ($0 / 60) % 9) }
        try await store.insert(Streams(hr: samples), deviceId: id ?? canonical)
    }

    private func daily(day: String, recovery: Double?) -> DailyMetric {
        DailyMetric(day: day, totalSleepMin: 450, efficiency: 0.92, deepMin: 90, remMin: 90, lightMin: 270,
                    disturbances: 2, restingHr: 52, avgHrv: 60, recovery: recovery, strain: nil,
                    exerciseCount: 0, spo2Pct: nil, skinTempDevC: nil, respRateBpm: 14, steps: nil,
                    activeKcalEst: nil)
    }

    private func night(daysAgo: Int, from: Int, to: Int, userEdited: Bool = false) -> CachedSleepSession {
        let start = midnight(daysAgo: daysAgo)
        return CachedSleepSession(startTs: start + from, endTs: start + to, efficiency: 0.92, restingHr: nil,
                                  avgHrv: nil, stagesJSON: nil, userEdited: userEdited)
    }

    private func stored(_ store: WhoopStore, _ key: String, _ day: String) async throws -> Double? {
        try await store.metricSeries(deviceId: computed, key: key, from: day, to: day).first?.value
    }

    private func persist(_ days: [String], _ repo: Repository, _ store: WhoopStore) async {
        await BodyBatteryLoader.persistDays(days, repo: repo, store: store, maxHR: 190, worker: worker)
    }

    private func reading(_ repo: Repository, daysAgo: Int) async -> BodyBatteryLoader.Reading? {
        await BodyBatteryLoader.reading(repo: repo, profile: ProfileStore(),
                                        dayStart: Date(timeIntervalSince1970: TimeInterval(midnight(daysAgo: daysAgo))),
                                        worker: worker)
    }

    func testPersistsTheFourKeysUnderTheComputedId() async throws {
        let (store, repo) = try await makeStore()
        let day = key(daysAgo: 2)
        try await wear(store, daysAgo: 2, hours: 0..<20)
        try await store.upsertDailyMetrics([daily(day: day, recovery: 66)], deviceId: computed)
        _ = try await store.upsertSleepSessions([night(daysAgo: 2, from: -3_600, to: 7 * 3_600)],
                                                deviceId: computed)

        await persist([day], repo, store)

        for k in keys {
            let value = try await stored(store, k, day)
            XCTAssertNotNil(value, k)
            let imported = try await store.metricSeries(deviceId: canonical, key: k, from: day, to: day)
            XCTAssertTrue(imported.isEmpty, k)
        }
    }

    func testPreviousDayEndIsCarriedIntoTheNextDay() async throws {
        let (store, repo) = try await makeStore()
        try await wear(store, daysAgo: 3, hours: 8..<20)
        try await wear(store, daysAgo: 2, hours: 12..<14)

        await persist([key(daysAgo: 2), key(daysAgo: 3)], repo, store)

        let end = try await stored(store, BodyBatteryLoader.endKey, key(daysAgo: 3))
        let first = await reading(repo, daysAgo: 2)?.points.first?.level
        XCTAssertNotEqual(try XCTUnwrap(end), BodyBatteryEngine.neutralLevel)
        // No score and nothing worn before noon, so the first slot still holds the carried level.
        XCTAssertEqual(try XCTUnwrap(first), try XCTUnwrap(end), accuracy: 1e-9)
    }

    /// The imported Charge wins over the computed one, for the pass and for Today before any cache loads.
    func testPassAndTodayScoreFromTheSameStoredInputs() async throws {
        let (store, repo) = try await makeStore()
        let day = key(daysAgo: 2)
        try await wear(store, daysAgo: 2, hours: 0..<20)
        try await store.upsertDailyMetrics([daily(day: day, recovery: 90)], deviceId: canonical)
        try await store.upsertDailyMetrics([daily(day: day, recovery: 20)], deviceId: computed)

        await persist([day], repo, store)
        let fromPass = try await stored(store, BodyBatteryLoader.endKey, day)
        XCTAssertTrue(repo.days.isEmpty)
        await worker.reset()
        let fromToday = await reading(repo, daysAgo: 2)?.level

        XCTAssertEqual(try XCTUnwrap(fromToday), try XCTUnwrap(fromPass), accuracy: 1e-9)
        try await store.upsertDailyMetrics([daily(day: day, recovery: 20)], deviceId: canonical)
        let lower = await reading(repo, daysAgo: 2)?.level
        XCTAssertLessThan(try XCTUnwrap(lower), try XCTUnwrap(fromPass))
    }

    func testRemovesRowsTheRecomputationNoLongerHas() async throws {
        let (store, repo) = try await makeStore()
        let unworn = key(daysAgo: 3), unscored = key(daysAgo: 2)
        try await wear(store, daysAgo: 2, hours: 8..<12)
        let stale = [unworn, unscored].flatMap { day in keys.map { MetricPoint(day: day, key: $0, value: 11) } }
        _ = try await store.upsertMetricSeries(stale + [MetricPoint(day: unworn, key: "steps_est", value: 5)],
                                               deviceId: computed)

        await persist([unworn, unscored], repo, store)

        for k in keys {
            let value = try await stored(store, k, unworn)
            XCTAssertNil(value, k)
        }
        let other = try await stored(store, "steps_est", unworn)
        XCTAssertEqual(other, 5)
        let recharge = try await stored(store, BodyBatteryLoader.rechargeKey, unscored)
        XCTAssertNil(recharge)
        let end = try await stored(store, BodyBatteryLoader.endKey, unscored)
        XCTAssertNotNil(end)
    }

    func testAPassComputesOnlyItsMostRecentDays() async throws {
        let (store, repo) = try await makeStore()
        let days = (1...30).map { key(daysAgo: $0) }
        for ago in [BodyBatteryLoader.passDays, BodyBatteryLoader.passDays + 1] {
            try await wear(store, daysAgo: ago, hours: 8..<10)
        }

        await persist(days, repo, store)

        let inside = try await stored(store, BodyBatteryLoader.endKey, key(daysAgo: BodyBatteryLoader.passDays))
        let outside = try await stored(store, BodyBatteryLoader.endKey, key(daysAgo: BodyBatteryLoader.passDays + 1))
        XCTAssertNotNil(inside)
        XCTAssertNil(outside)
    }

    /// An imported night is not lengthened by the computed one beside it; a hand-edited one replaces it.
    func testOverlappingComputedSleepDoesNotExtendAnImportedNight() async throws {
        let (store, repo) = try await makeStore()
        let day = key(daysAgo: 2)
        try await wear(store, daysAgo: 2, hours: 0..<20)
        try await store.upsertDailyMetrics([daily(day: day, recovery: 66)], deviceId: canonical)
        _ = try await store.upsertSleepSessions([night(daysAgo: 2, from: 0, to: 5 * 3_600)], deviceId: canonical)
        let importedOnly = await reading(repo, daysAgo: 2)?.points

        _ = try await store.upsertSleepSessions([night(daysAgo: 2, from: 60, to: 9 * 3_600)], deviceId: computed)
        let withComputed = await reading(repo, daysAgo: 2)?.points
        XCTAssertEqual(withComputed, try XCTUnwrap(importedOnly))

        _ = try await store.upsertSleepSessions(
            [night(daysAgo: 2, from: 120, to: 3 * 3_600, userEdited: true)], deviceId: computed)
        let edited = await reading(repo, daysAgo: 2)?.points
        XCTAssertNotEqual(edited, importedOnly)
    }

    func testActiveGarminWatchYieldsItsOwnSamplesAndWritesNothing() async throws {
        let (store, repo) = try await makeStore()
        let watch = "garmin-TEST-0001"
        let registry = DeviceRegistryStore(dbQueue: store.registryWriter)
        try registry.add(PairedDevice(id: watch, brand: "Garmin", model: "Forerunner 165", sourceKind: .garmin,
                                      capabilities: [.hr], status: .paired, addedAt: 1, lastSeenAt: 1))
        try registry.setActive(watch)
        let start = midnight(daysAgo: 2)
        var ingest = GarminFileIngest(file: GarminSyncedFileRow(fileIndex: 1, dataType: 128, subType: 32,
                                                               fileNumber: 1, ts: start, size: 1))
        ingest.deviceMetric = [(3_600, 40.0), (7_200, 55.0)].map {
            DeviceMetricSample(ts: start + $0.0, kind: .bodyBattery, value: $0.1, source: "fit227")
        }
        _ = try await store.ingestGarminFile(ingest, deviceId: watch, ingestedAt: start)
        try await wear(store, daysAgo: 2, hours: 8..<12)
        let day = key(daysAgo: 2)
        _ = try await store.upsertMetricSeries(
            [MetricPoint(day: day, key: BodyBatteryLoader.endKey, value: 11)], deviceId: computed)

        let got = await reading(repo, daysAgo: 2)
        await persist([day], repo, store)

        XCTAssertEqual(got?.isGarmin, true)
        XCTAssertEqual(got?.points.map(\.level), [40, 55])
        XCTAssertEqual(got?.level, 55)
        let kept = try await stored(store, BodyBatteryLoader.endKey, day)
        XCTAssertEqual(kept, 11)
        let charged = try await stored(store, BodyBatteryLoader.chargedKey, day)
        XCTAssertNil(charged)
    }

    private func counts() async -> (written: Int, scored: Int) {
        (await worker.rowsWritten, await worker.daysScored)
    }

    private func figures(_ store: WhoopStore, _ day: String) async throws -> [Double?] {
        var out: [Double?] = []
        for k in keys { out.append(try await stored(store, k, day)) }
        return out
    }

    private func seededDays() async throws -> (WhoopStore, Repository, [String]) {
        let (store, repo) = try await makeStore()
        let days = [key(daysAgo: 3), key(daysAgo: 2)]
        for ago in [3, 2] { try await wear(store, daysAgo: ago, hours: 0..<20) }
        try await store.upsertDailyMetrics(days.map { daily(day: $0, recovery: 66) }, deviceId: computed)
        _ = try await store.upsertSleepSessions([night(daysAgo: 2, from: -3_600, to: 7 * 3_600)],
                                                deviceId: computed)
        return (store, repo, days)
    }

    func testAnUnchangedPassScoresAndWritesNothingBeforeAndAfterARelaunch() async throws {
        let (store, repo, days) = try await seededDays()
        await persist(days, repo, store)
        let first = try await figures(store, days[1])
        let before = await counts()

        await persist(days, repo, store)
        await worker.forgetMemos()
        await persist(days, repo, store)

        let after = await counts()
        XCTAssertEqual(after.written, before.written)
        XCTAssertEqual(after.scored, before.scored)
        let kept = try await figures(store, days[1])
        XCTAssertEqual(kept, first)

        // A from-scratch computation reaches the same figures.
        await worker.reset()
        await persist(days, repo, store)
        let again = await counts()
        XCTAssertEqual(again.scored, after.scored + 2)
        XCTAssertEqual(again.written, after.written)
    }

    func testAChangedOrMissingRowIsPutBackAfterARelaunch() async throws {
        let (store, repo, days) = try await seededDays()
        await persist(days, repo, store)
        let first = try await figures(store, days[1])
        _ = try await store.deleteMetricSeriesPoint(deviceId: computed, day: days[1], key: BodyBatteryLoader.endKey)
        await worker.forgetMemos()

        await persist(days, repo, store)

        let repaired = try await figures(store, days[1])
        XCTAssertEqual(repaired, first)
    }

    /// The worker's own reads give the engine what the repository's facades give it.
    func testTheReadingEqualsTheEngineOverTheRepositoryReads() async throws {
        let (store, repo) = try await makeStore()
        try await wear(store, daysAgo: 2, hours: 0..<20)
        let from = midnight(daysAgo: 2), end = midnight(daysAgo: 1)
        let hr = await repo.hrSamples(from: from, to: end - 1, limit: 200_000)
        let expected = BodyBatteryEngine.computeFromStreams(BodyBatteryEngine.Inputs(
            dayStartTs: from, endTs: end, charge: nil, rest: nil, previousEnd: nil, hrvRatio: nil, sleeps: [],
            hr: hr, gravity: [], restingHR: StrainScorer.defaultRestingHR, maxHR: Double(ProfileStore().hrMax)),
            rr: [], tzOffsetSeconds: calendar.timeZone.secondsFromGMT(for: Date(timeIntervalSince1970: TimeInterval(from))))

        let got = await reading(repo, daysAgo: 2)

        XCTAssertEqual(got?.points, try XCTUnwrap(expected).points)
        XCTAssertEqual(got?.level, expected?.endLevel)
    }

    func testAStrictUnionThrowsAFailedReadAndTheDefaultReadsItAsEmpty() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = try await WhoopStore(path: url.path)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        for table in ["hrSample", "rrInterval", "gravitySample"] {
            XCTAssertEqual(sqlite3_exec(db, "DROP TABLE \(table)", nil, nil, nil), SQLITE_OK, table)
        }

        for ids in [[canonical], [canonical, "other"]] {
            let hr = try await Repository.hrUnion(store: store, deviceId: canonical, ids: ids,
                                                  from: 0, to: 1, limit: 1)
            let rr = try await Repository.rrUnion(store: store, deviceId: canonical, ids: ids,
                                                  from: 0, to: 1, limit: 1)
            let gravity = try await Repository.gravityUnion(store: store, ids: ids, from: 0, to: 1, limit: 1)
            XCTAssertTrue(hr.isEmpty && rr.isEmpty && gravity.isEmpty)
            do {
                _ = try await Repository.hrUnion(store: store, deviceId: canonical, ids: ids,
                                                 from: 0, to: 1, limit: 1, strict: true)
                XCTFail("hr")
            } catch {}
            do {
                _ = try await Repository.rrUnion(store: store, deviceId: canonical, ids: ids,
                                                 from: 0, to: 1, limit: 1, strict: true)
                XCTFail("rr")
            } catch {}
            do {
                _ = try await Repository.gravityUnion(store: store, ids: ids, from: 0, to: 1, limit: 1,
                                                      strict: true)
                XCTFail("gravity")
            } catch {}
        }
    }

    func testACancelledTaskReadsAndWritesNothing() async throws {
        let (store, repo, days) = try await seededDays()
        let before = await counts()
        let task = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            await persist(days, repo, store)
            return await reading(repo, daysAgo: 2)
        }
        let got = await task.value
        XCTAssertNil(got)
        let after = await counts()
        XCTAssertEqual(after.scored, before.scored)
        XCTAssertEqual(after.written, before.written)
    }
}
