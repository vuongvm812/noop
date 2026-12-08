import Foundation
import StrandAnalytics
import WhoopProtocol
import WhoopStore

/// The store half of Body Battery: reads one day's inputs, runs `BodyBatteryEngine`, and banks the daily
/// figures under the computed "-noop" id. The scoring pass and Today both go through `update`, which reads
/// every input from the store with one precedence, so neither can overwrite the other with a different
/// answer.
///
/// A paired Garmin watch that is the active device reports its own Body Battery, which wins: nothing is
/// computed, written or removed then.
enum BodyBatteryLoader {

    static let chargedKey = "body_battery_charged"
    static let drainedKey = "body_battery_drained"
    static let endKey = "body_battery_end"
    /// What the night put back; the weekly digest's recharge row.
    static let rechargeKey = "body_battery_recharge"

    /// Where the engine's scoring pass writes, the same id as its other computed series.
    static var computedId: String { Repository.whoopSource + "-noop" }

    /// The most days one scoring pass computes. A full-history repair hands over years of days.
    static let passDays = 21
    /// The days before the scored one that its HRV baseline is folded from.
    static let hrvBaselineDays = 60

    /// One day as Today draws it.
    struct Reading: Equatable {
        let points: [BodyBatteryEngine.Point]
        let level: Double
        let isGarmin: Bool
    }

    /// What a computation was made from, so an unchanged day is not read and scored again.
    private struct Memo {
        let signature: String
        let result: BodyBatteryEngine.Result?
    }

    @MainActor private static var memos: [String: Memo] = [:]

    /// The selected day's reading: the Garmin watch's samples when it is active, else NOOP's series.
    /// nil when the day has nothing to show.
    @MainActor
    static func reading(repo: Repository, profile: ProfileStore, dayStart: Date,
                        now: Date = Date(), calendar: Calendar = .current) async -> Reading? {
        guard let store = await repo.storeHandle() else { return nil }
        let from = Int(dayStart.timeIntervalSince1970)
        if let watchId = activeGarminId(store: store, repo: repo) {
            let to = nextDayStart(dayStart, calendar) - 1
            let samples = (try? await store.deviceMetricSamples(deviceId: watchId, kind: .bodyBattery,
                                                                from: from, to: to)) ?? []
            let points = samples.map { BodyBatteryEngine.Point(ts: $0.ts, level: $0.value) }
            return points.last.map { Reading(points: points, level: $0.level, isGarmin: true) }
        }
        let key = WeeklyDigestLoader.dayKey(from, calendar)
        guard let scores = try? await scores(from: key, to: key, repo: repo, store: store, calendar: calendar),
              let result = await update(key, scores: scores, repo: repo, store: store,
                                        maxHR: Double(profile.hrMax), now: now, calendar: calendar)
        else { return nil }
        return Reading(points: result.points, level: result.endLevel, isGarmin: false)
    }

    /// The scoring pass's half, run after its scores and sleep sessions are stored: the most recent
    /// `passDays` of `days`, oldest first so a day with no score carries the previous one's end level.
    /// Each day is banked as soon as it is computed.
    @MainActor
    static func persistDays(_ days: [String], repo: Repository, store: WhoopStore, maxHR: Double,
                            now: Date = Date(), calendar: Calendar = .current) async {
        let recent = days.sorted().suffix(passDays)
        guard activeGarminId(store: store, repo: repo) == nil,
              let first = recent.first, let last = recent.last,
              let scores = try? await scores(from: first, to: last, repo: repo, store: store, calendar: calendar)
        else { return }
        var paceMark = DispatchTime.now().uptimeNanoseconds
        for key in recent {
            await RescoreBackgroundScheduler.paceIfBackgrounded(since: &paceMark)
            _ = await update(key, scores: scores, repo: repo, store: store,
                             maxHR: maxHR, now: now, calendar: calendar)
        }
    }

    // MARK: - Stored inputs

    /// Everything a span of days is scored from besides the raw streams.
    private struct Scores {
        let daily: [String: DailyMetric]
        let importedRest: [String: Double]
        let computedRest: [String: Double]
        let sleeps: [CachedSleepSession]

        /// `Repository.restScore` over the figures read here.
        func rest(_ day: String) -> Double? {
            daily[day].flatMap {
                Repository.restScore($0, imported: Self.figures(importedRest[day]),
                                     computed: Self.figures(computedRest[day]))
            }
        }

        /// The night's HRV over the baseline of the `hrvBaselineDays` before it.
        func hrvRatio(_ day: String) -> Double? {
            let oldest = WeeklyDigestEngine.addDays(day, -BodyBatteryLoader.hrvBaselineDays)
            let baseline = Baselines.foldHistory(
                daily.values.filter { $0.day >= oldest && $0.day < day }.sorted { $0.day < $1.day }.map(\.avgHrv),
                cfg: Baselines.metricCfg["hrv"]!)
            guard baseline.usable, baseline.baseline > 0 else { return nil }
            return daily[day]?.avgHrv.map { $0 / baseline.baseline }
        }

        private static func figures(_ performance: Double?) -> ImportedSleepFigures {
            var out = ImportedSleepFigures()
            out.performancePct = performance
            return out
        }
    }

    /// The one resolver of the stored inputs, merged as `Repository.refresh` merges them: imported daily
    /// fields over computed ones, a hand-edited night's computed sleep over the import, wearable exports
    /// underneath. Read from the store rather than the published caches, which the pass has not reloaded
    /// yet and Today may not have loaded at all. Throws when a read fails, so a failure is never taken
    /// for an absent value.
    @MainActor
    private static func scores(from: String, to: String, repo: Repository, store: WhoopStore,
                               calendar: Calendar) async throws -> Scores {
        let oldest = WeeklyDigestEngine.addDays(from, -hrvBaselineDays)
        guard let oldestTs = WeeklyDigestLoader.dayStart(oldest, calendar),
              let newestTs = WeeklyDigestLoader.dayStart(to, calendar) else { throw ReadFailed() }
        let lo = oldestTs - 86_400, hi = newestTs + 2 * 86_400
        let rawIds = try rawIds(store: store, repo: repo)
        let computedSleeps = try await sleepBlocks(rawIds.map { $0 + "-noop" }, store: store, from: lo, to: hi)
        let sleeps = SleepMerge.fillingGaps(
            mergedSleeps(imported: try await sleepBlocks(rawIds, store: store, from: lo, to: hi),
                         computed: computedSleeps),
            history: try await sleepBlocks(repo.historyReadIds, store: store, from: lo, to: hi),
            endDay: Repository.localEndDayKey)

        let imported = try await dailyRows(repo.importedReadIds, store: store, from: oldest, to: to)
        let computed = try await dailyRows(repo.computedReadIds, store: store, from: oldest, to: to)
        let daily = Repository.foldWearableHistory(
            Repository.mergeDaily(imported: imported, computed: computed,
                                  userEditedDays: Repository.userEditedDays(computedSleeps)),
            history: try await dailyRows(repo.historyReadIds, store: store, from: oldest, to: to))

        let restKey = "sleep_performance"
        let importedRestIds = repo.importedReadIds
            + (WearableHistory.seriesKeyAllowed(restKey) ? repo.historyReadIds : [])
        return Scores(
            daily: Dictionary(daily.map { ($0.day, $0) }, uniquingKeysWith: { _, b in b }),
            importedRest: try await series(restKey, ids: importedRestIds, store: store, from: from, to: to),
            computedRest: try await series(restKey, ids: repo.computedReadIds, store: store, from: from, to: to),
            sleeps: sleeps)
    }

    private static func dailyRows(_ ids: [String], store: WhoopStore,
                                  from: String, to: String) async throws -> [DailyMetric] {
        var lists: [[DailyMetric]] = []
        for id in ids { lists.append(try await store.dailyMetrics(deviceId: id, from: from, to: to)) }
        return Repository.coalesceUnion(lists)
    }

    /// One value per day, the earlier id winning.
    private static func series(_ key: String, ids: [String], store: WhoopStore,
                               from: String, to: String) async throws -> [String: Double] {
        var out: [String: Double] = [:]
        for id in ids {
            for p in try await store.metricSeries(deviceId: id, key: key, from: from, to: to)
            where out[p.day] == nil {
                out[p.day] = p.value
            }
        }
        return out
    }

    private static func sleepBlocks(_ ids: [String], store: WhoopStore,
                                    from: Int, to: Int) async throws -> [CachedSleepSession] {
        var blocks: [CachedSleepSession] = []
        for id in ids { blocks += try await store.sleepSessions(deviceId: id, from: from, to: to, limit: 4000) }
        return Repository.dedupBlocks(blocks)
    }

    /// Imported blocks, plus the computed ones that overlap none of them: a union of the two would
    /// lengthen the night wherever their bounds differ. A hand-edited computed block replaces the import
    /// it overlaps, so a trimmed night stays trimmed.
    private static func mergedSleeps(imported: [CachedSleepSession],
                                     computed: [CachedSleepSession]) -> [CachedSleepSession] {
        func overlaps(_ s: CachedSleepSession, _ others: [CachedSleepSession]) -> Bool {
            others.contains { s.effectiveStartTs < $0.endTs && $0.effectiveStartTs < s.endTs }
        }
        let edited = computed.filter(\.userEdited)
        let kept = edited + imported.filter { !overlaps($0, edited) }
        return kept + computed.filter { !$0.userEdited && !overlaps($0, kept) }
    }

    /// The ids `Repository`'s raw-stream facades read, resolved here so that a failed registry read
    /// throws instead of narrowing the list.
    @MainActor
    private static func rawIds(store: WhoopStore, repo: Repository) throws -> [String] {
        let whoops = try DeviceRegistryStore(dbQueue: store.registryWriter).all()
            .filter { $0.brand.caseInsensitiveCompare("WHOOP") == .orderedSame }.map(\.id)
        return Repository.rawWhoopSourceIds(activeDeviceId: repo.deviceId, registeredWhoopIds: whoops)
    }

    // MARK: - One day

    private struct ReadFailed: Error {}

    /// Compute one day and bring its stored rows into line with the answer. When a read fails, nothing is
    /// written or removed.
    @MainActor
    private static func update(_ key: String, scores: Scores, repo: Repository, store: WhoopStore,
                               maxHR: Double, now: Date, calendar: Calendar) async -> BodyBatteryEngine.Result? {
        do {
            let result = try await day(key, scores: scores, repo: repo, store: store,
                                       maxHR: maxHR, now: now, calendar: calendar)
            try await persist(result, day: key, store: store)
            return result
        } catch {
            return nil
        }
    }

    /// One day through the engine, or nil without heart rate: a day the strap was not worn has no
    /// reserve to report, whatever scores an import gave it.
    @MainActor
    private static func day(_ key: String, scores: Scores, repo: Repository, store: WhoopStore,
                            maxHR: Double, now: Date, calendar: Calendar) async throws -> BodyBatteryEngine.Result? {
        guard let from = WeeklyDigestLoader.dayStart(key, calendar) else { throw ReadFailed() }
        let start = Date(timeIntervalSince1970: TimeInterval(from))
        let end = min(nextDayStart(start, calendar), Int(now.timeIntervalSince1970))
        guard end > from else { return nil }
        let ids = try rawIds(store: store, repo: repo)
        var worn = false
        for id in ids where !worn {
            worn = try await store.hasHrInWindow(deviceId: id, from: from, to: end - 1)
        }
        guard worn else {
            memos[key] = nil
            return nil
        }

        let daily = scores.daily[key]
        let rest = scores.rest(key)
        let hrvRatio = scores.hrvRatio(key)
        let previous = WeeklyDigestEngine.addDays(key, -1)
        let previousEnd = try await store.metricSeries(deviceId: computedId, key: endKey,
                                                       from: previous, to: previous).last?.value
        let sleeps = scores.sleeps.filter { $0.startTs >= from - 86_400 && $0.startTs <= end }
            .map { BodyBatteryEngine.SleepSpan(start: $0.effectiveStartTs, end: $0.endTs) }
        let tz = calendar.timeZone.secondsFromGMT(for: start)

        // Every raw stream the engine reads (an offload commits HR before R-R and motion), then every
        // other input that can move. The end moves the series by whole slots.
        var streams: [String] = []
        for id in ids {
            let hr = try await store.hrFingerprint(deviceId: id, from: from, to: end - 1)
            let others = try await store.dayStreamFingerprint(deviceId: id, from: from, to: end - 1)
            streams.append("\(id):\(hr.count):\(hr.maxTs):\(others)")
        }
        let signature = (streams + ["\(from)", "\((end - from) / BodyBatteryEngine.slotSeconds)", "\(tz)",
                                    "\(daily?.recovery ?? -1)", "\(rest ?? -1)", "\(previousEnd ?? -1)",
                                    "\(hrvRatio ?? -1)", "\(daily?.restingHr ?? -1)", "\(maxHR)",
                                    sleeps.map { "\($0.start)-\($0.end)" }.joined(separator: ",")])
            .joined(separator: "|")
        if let memo = memos[key], memo.signature == signature { return memo.result }

        let hr = await repo.hrSamples(from: from, to: end - 1, limit: 200_000)
        // The rows are there, so an empty read is a failed one.
        guard !hr.isEmpty else { throw ReadFailed() }
        let rr = await repo.rrIntervals(from: from, to: end - 1, limit: 200_000)
        let gravity = await repo.gravitySamplesUnion(from: from, to: end - 1, limit: 200_000)
        let charge = daily?.recovery
        let restingHR = daily?.restingHr.map(Double.init) ?? StrainScorer.defaultRestingHR
        let result = await runUnescalated {
            BodyBatteryEngine.computeFromStreams(BodyBatteryEngine.Inputs(
                dayStartTs: from, endTs: end, charge: charge, rest: rest, previousEnd: previousEnd,
                hrvRatio: hrvRatio, sleeps: sleeps, hr: hr, gravity: gravity,
                restingHR: restingHR, maxHR: maxHR), rr: rr, tzOffsetSeconds: tz)
        }
        memos[key] = Memo(signature: signature, result: result)
        return result
    }

    /// Write the day's figures, and remove the ones an earlier computation left that this one no longer has.
    private static func persist(_ result: BodyBatteryEngine.Result?, day: String, store: WhoopStore) async throws {
        var points: [MetricPoint] = []
        if let r = result {
            points.append(MetricPoint(day: day, key: chargedKey, value: r.charged))
            points.append(MetricPoint(day: day, key: drainedKey, value: r.drained))
            points.append(MetricPoint(day: day, key: endKey, value: r.endLevel))
            if let recharge = r.overnightRecharge {
                points.append(MetricPoint(day: day, key: rechargeKey, value: recharge))
            }
        }
        if !points.isEmpty { _ = try await store.upsertMetricSeries(points, deviceId: computedId) }
        let written = Set(points.map(\.key))
        for key in [chargedKey, drainedKey, endKey, rechargeKey] where !written.contains(key) {
            _ = try await store.deleteMetricSeriesPoint(deviceId: computedId, day: day, key: key)
        }
    }

    /// NOOP's computed overnight recharge per day in the range.
    @MainActor
    static func computedRecharge(store: WhoopStore, from: String, to: String) async -> [String: Double] {
        let rows = (try? await store.metricSeries(deviceId: computedId, key: rechargeKey,
                                                  from: from, to: to)) ?? []
        return Dictionary(rows.map { ($0.day, $0.value) }, uniquingKeysWith: { _, b in b })
    }

    @MainActor
    private static func activeGarminId(store: WhoopStore, repo: Repository) -> String? {
        let active = (try? DeviceRegistryStore(dbQueue: store.registryWriter).activeDeviceId()) ?? repo.deviceId
        return FusionSource.isGarminWatchId(active) ? active : nil
    }

    private static func nextDayStart(_ dayStart: Date, _ calendar: Calendar) -> Int {
        let next = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: dayStart))
        return Int((next ?? dayStart.addingTimeInterval(86_400)).timeIntervalSince1970)
    }

    @MainActor
    static func resetForTest() { memos.removeAll() }
}
