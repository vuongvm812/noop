import XCTest
import Foundation
import StrandAnalytics
import WhoopProtocol
import WhoopStore
@testable import Strand

/// Opt-in timing of a manual-sync round over a seeded store of 21 worn days, with a dump of every figure it
/// computed so two builds can be diffed. Skipped unless `NOOP_PERF_DIR` names a directory
/// (`TEST_RUNNER_NOOP_PERF_DIR=… xcodebuild test -only-testing:StrandTests/SyncPerfBenchmarkTests`).
@MainActor
final class SyncPerfBenchmarkTests: XCTestCase {
    private let canonical = "my-whoop"
    private let computed = "my-whoop-noop"
    private let calendar = Calendar.current

    private func midnight(daysAgo: Int) -> Int {
        let today = calendar.startOfDay(for: Date())
        return Int(calendar.date(byAdding: .day, value: -daysAgo, to: today)!.timeIntervalSince1970)
    }

    /// 1 Hz heart rate, R-R and gravity for 21 days: asleep 23:00–07:00, a run on every third day.
    private func seed(_ store: WhoopStore) async throws {
        for ago in 0...20 {
            let start = midnight(daysAgo: ago)
            let end = ago == 0 ? min(start + 8 * 3_600, Int(Date().timeIntervalSince1970)) : start + 86_400
            var hr: [HRSample] = [], rr: [RRInterval] = [], gravity: [GravitySample] = []
            for ts in start..<max(start, end) {
                let s = ts - start
                let asleep = s < 7 * 3_600 || s >= 23 * 3_600
                let running = ago % 3 == 0 && s >= 17 * 3_600 && s < 18 * 3_600
                let bpm = running ? 150 + s % 11 : asleep ? 50 + (s / 600 + ago) % 5 : 72 + (s / 300 + ago) % 17
                hr.append(HRSample(ts: ts, bpm: bpm))
                rr.append(RRInterval(ts: ts, rrMs: 60_000 / bpm + (s * 7 + ago * 3) % 41 - 20))
                let wobble = asleep ? 0.002 * Double(s % 3) : 0.2 * Double(s % 7)
                gravity.append(GravitySample(ts: ts, x: wobble, y: 0, z: 1))
            }
            try await store.insert(Streams(hr: hr, rr: rr, gravity: gravity), deviceId: canonical)
            if ago % 3 == 0, ago > 0 {
                let run = start + 17 * 3_600
                _ = try await store.upsertWorkouts([WorkoutRow(
                    startTs: run, endTs: run + 3_600, sport: "Running", source: "manual", durationS: 3_600,
                    energyKcal: nil, avgHr: 155, maxHr: 161, strain: nil, distanceM: 10_000 + Double(ago * 10),
                    zonesJSON: nil, notes: nil, steps: nil)], deviceId: canonical)
            }
        }
    }

    /// Runs `work` and reports how long it took and the CPU the main thread spent meanwhile, which includes
    /// the host app's own idle activity (the "idle" line is that floor).
    private func measure(_ label: String, _ work: () async -> Void) async -> String {
        // A 1 ms heartbeat on the main actor: the longest gap between two beats is the longest main stall.
        let beat = Task { @MainActor () -> Double in
            var last = DispatchTime.now().uptimeNanoseconds, worst: UInt64 = 0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000)
                let now = DispatchTime.now().uptimeNanoseconds
                worst = max(worst, now &- last)
                last = now
            }
            return Double(worst) / 1_000_000
        }
        await Task.yield()
        let cpuStart = mainThreadCPUms()
        let start = DispatchTime.now().uptimeNanoseconds
        await work()
        let wall = Double(DispatchTime.now().uptimeNanoseconds &- start) / 1_000_000
        let cpu = mainThreadCPUms() - cpuStart
        beat.cancel()
        let stall = await beat.value
        return String(format: "%@: wall %.0f ms, main-thread CPU %.0f ms, longest main stall %.0f ms",
                      label, wall, cpu, stall)
    }

    /// CPU the main thread has used; the class is `@MainActor`, so this is read on it.
    private func mainThreadCPUms() -> Double {
        Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1_000_000
    }

    private func dump(_ store: WhoopStore) async throws -> String {
        var lines: [String] = []
        for ago in 1...20 {
            let day = WeeklyDigestLoader.dayKey(midnight(daysAgo: ago), calendar)
            for d in try await store.dailyMetrics(deviceId: computed, from: day, to: day) {
                lines.append("d-\(ago) daily \(String(describing: d).replacingOccurrences(of: day, with: "D"))")
            }
            for key in try await store.metricKeys(deviceId: computed).sorted() {
                for p in try await store.metricSeries(deviceId: computed, key: key, from: day, to: day) {
                    lines.append("d-\(ago) \(key)=\(p.value)")
                }
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    func testManualSyncRound() async throws {
        guard let dir = ProcessInfo.processInfo.environment["NOOP_PERF_DIR"] else {
            throw XCTSkip("set NOOP_PERF_DIR to run the benchmark")
        }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("perf-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: file) }
        let store = try await WhoopStore(path: file.path)
        try await store.upsertDevice(id: canonical, mac: nil, name: "WHOOP")
        try await seed(store)
        let repo = Repository(deviceId: canonical)
        repo.setStoreForTesting(store)
        let engine = IntelligenceEngine(repo: repo, profile: ProfileStore(), deviceId: canonical)
        var log: [String] = []
        engine.diagnosticSink = { line, _ in
            if line.hasPrefix("analyzeRecent") || line.hasPrefix("re-score") { log.append(line) }
        }
        await BodyBatteryWorker.shared.reset()
        var report: [String] = []

        report.append(await measure("idle 10 s") { try? await Task.sleep(nanoseconds: 10_000_000_000) })
        report.append(await measure("cold analyzeRecent") {
            await engine.analyzeRecent(force: true, skipIfUnchanged: false, triggerLabel: "bench")
        })
        // One hand-edited night, so a pass has a night to self-heal.
        if let night = repo.sleeps.dropLast().last {
            await repo.editSleepTimes(detectedStartTs: night.startTs, oldEndTs: night.endTs,
                                      storedStagesJSON: night.stagesJSON,
                                      newStartTs: night.effectiveStartTs + 600, newEndTs: night.endTs)
            await manualRound(repo, engine)
        }
        report.append("seeded sleep nights \(repo.sleeps.count)")
        for round in 1...3 {
            let seq = repo.refreshSeq
            report.append(await measure("manual round \(round), nothing new") {
                await self.manualRound(repo, engine)
            })
            report.append("manual round \(round): refreshSeq bumps \(repo.refreshSeq - seq)")
            report.append("manual round \(round): day-cycle loads cached \(engine.dayCycleCache.loadHits) "
                          + "scored \(engine.dayCycleCache.loadMisses)")
        }
        report.append(await measure("race history, unchanged inputs") {
            _ = await repo.racePredictions(persistHistory: true)
        })
        let days = (0...20).map { WeeklyDigestLoader.dayKey(midnight(daysAgo: $0), calendar) }
        await BodyBatteryLoader.persistDays(days, repo: repo, store: store, maxHR: 190)
        report.append(await measure("Body Battery 21 days, warm") {
            await BodyBatteryLoader.persistDays(days, repo: repo, store: store, maxHR: 190)
        })
        await BodyBatteryWorker.shared.reset()
        report.append(await measure("Body Battery 21 days, cold") {
            await BodyBatteryLoader.persistDays(days, repo: repo, store: store, maxHR: 190)
        })

        let out = URL(fileURLWithPath: dir)
        try (report + log).joined(separator: "\n").write(
            to: out.appendingPathComponent("timings.txt"), atomically: true, encoding: .utf8)
        try await dump(store).write(to: out.appendingPathComponent("figures.txt"), atomically: true, encoding: .utf8)
    }

    /// The store work `AppModel.runManualRecompute` does, in its order.
    private func manualRound(_ repo: Repository, _ engine: IntelligenceEngine) async {
        await engine.analyzeRecent(force: true, skipIfUnchanged: false, triggerLabel: "manual", publishes: false)
        _ = await repo.racePredictions(persistHistory: true)
        StressDayCurve.invalidate()
        await repo.publishManualRecompute()
    }
}
