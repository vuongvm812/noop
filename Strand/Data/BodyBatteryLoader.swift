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
///
/// The reads, merges and scoring run on `BodyBatteryWorker`, off the main actor; the entry points here only
/// capture which ids the repository reads.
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

    /// The ids `Repository`'s reads union, captured on the main actor for the worker.
    struct Sources: Sendable {
        let deviceId: String
        let importedReadIds: [String]
        let computedReadIds: [String]
        let historyReadIds: [String]

        @MainActor
        init(_ repo: Repository) {
            deviceId = repo.deviceId
            importedReadIds = repo.importedReadIds
            computedReadIds = repo.computedReadIds
            historyReadIds = repo.historyReadIds
        }
    }

    /// The selected day's reading: the Garmin watch's samples when it is active, else NOOP's series.
    /// nil when the day has nothing to show, or the calling task was cancelled.
    @MainActor
    static func reading(repo: Repository, profile: ProfileStore, dayStart: Date,
                        now: Date = Date(), calendar: Calendar = .current,
                        worker: BodyBatteryWorker = .shared) async -> Reading? {
        guard let store = await repo.storeHandle() else { return nil }
        return await worker.reading(
            sources: Sources(repo), store: store, dayStart: dayStart, maxHR: Double(profile.hrMax),
            now: now, calendar: calendar)
    }

    /// The scoring pass's half, run after its scores and sleep sessions are stored: the most recent
    /// `passDays` of `days`, oldest first so a day with no score carries the previous one's end level.
    /// Each day is banked as soon as it is computed.
    @MainActor
    static func persistDays(_ days: [String], repo: Repository, store: WhoopStore, maxHR: Double,
                            now: Date = Date(), calendar: Calendar = .current,
                            worker: BodyBatteryWorker = .shared) async {
        await worker.persistDays(days, sources: Sources(repo), store: store, maxHR: maxHR,
                                                   now: now, calendar: calendar)
    }

    /// NOOP's computed overnight recharge per day in the range.
    @MainActor
    static func computedRecharge(store: WhoopStore, from: String, to: String) async -> [String: Double] {
        let rows = (try? await store.metricSeries(deviceId: computedId, key: rechargeKey,
                                                  from: from, to: to)) ?? []
        return Dictionary(rows.map { ($0.day, $0.value) }, uniquingKeysWith: { _, b in b })
    }
}

/// `BodyBatteryLoader`'s work, run off the main actor. Not serialised across awaits: a Today reading and a
/// pass can interleave on a day, which the next pass settles.
actor BodyBatteryWorker {

    static let shared = BodyBatteryWorker()

    private typealias Loader = BodyBatteryLoader
    private typealias Sources = BodyBatteryLoader.Sources

    /// What a computation was made from, so an unchanged day is not read and scored again.
    private struct Memo {
        let signature: String
        let result: BodyBatteryEngine.Result?
    }

    /// What survives a launch: enough to leave an unchanged day's stored figures alone, not to draw it.
    private struct Banked: Codable, Equatable {
        let signature: String
        let figures: [String: Double]
    }

    private struct Ledger: Codable {
        var build: String
        var days: [String: Banked]
    }

    private let ledgerKey: String

    /// The app uses `shared`; a test takes its own, so nothing else moves its counts.
    init(ledgerKey: String = "bodyBattery.ledger.v1") {
        self.ledgerKey = ledgerKey
    }

    private var memos: [String: Memo] = [:]
    private var ledger: Ledger?
    /// Rows upserted or deleted, and days run through the engine, since the process began. For tests.
    private(set) var rowsWritten = 0
    private(set) var daysScored = 0

    /// The engine can change without the data doing so, so the record holds for one executable only.
    private static let build: String = {
        let info = Bundle.main.infoDictionary
        let modified = Bundle.main.executableURL.flatMap {
            try? FileManager.default.attributesOfItem(atPath: $0.path)[.modificationDate] as? Date
        }
        return "\(info?["CFBundleShortVersionString"] ?? "")-\(info?["CFBundleVersion"] ?? "")-"
            + "\(modified?.timeIntervalSince1970 ?? 0)"
    }()

    /// Drop the in-memory memos only, as a relaunch does.
    func forgetMemos() {
        memos.removeAll()
        ledger = nil
    }

    func reset() {
        forgetMemos()
        UserDefaults.standard.removeObject(forKey: ledgerKey)
    }

    func reading(sources: BodyBatteryLoader.Sources, store: WhoopStore, dayStart: Date, maxHR: Double,
                 now: Date, calendar: Calendar) async -> BodyBatteryLoader.Reading? {
        guard !Task.isCancelled else { return nil }
        let from = Int(dayStart.timeIntervalSince1970)
        if let watchId = activeGarminId(store: store, sources: sources) {
            let to = nextDayStart(dayStart, calendar) - 1
            let samples = (try? await store.deviceMetricSamples(deviceId: watchId, kind: .bodyBattery,
                                                                from: from, to: to)) ?? []
            let points = samples.map { BodyBatteryEngine.Point(ts: $0.ts, level: $0.value) }
            return points.last.map { .init(points: points, level: $0.level, isGarmin: true) }
        }
        let key = WeeklyDigestLoader.dayKey(from, calendar)
        guard let scores = try? await scores(from: key, to: key, sources: sources, store: store, calendar: calendar),
              let result = await update(key, scores: scores, sources: sources, store: store,
                                        maxHR: maxHR, now: now, calendar: calendar, needsSeries: true)
        else { return nil }
        return .init(points: result.points, level: result.endLevel, isGarmin: false)
    }

    func persistDays(_ days: [String], sources: BodyBatteryLoader.Sources, store: WhoopStore, maxHR: Double,
                     now: Date, calendar: Calendar) async {
        let recent = days.sorted().suffix(Loader.passDays)
        guard activeGarminId(store: store, sources: sources) == nil,
              let first = recent.first, let last = recent.last,
              let scores = try? await scores(from: first, to: last, sources: sources, store: store,
                                             calendar: calendar)
        else { return }
        var paceMark = DispatchTime.now().uptimeNanoseconds
        for key in recent {
            guard !Task.isCancelled else { return }
            await RescoreBackgroundScheduler.paceIfBackgrounded(since: &paceMark)
            _ = await update(key, scores: scores, sources: sources, store: store,
                             maxHR: maxHR, now: now, calendar: calendar, needsSeries: false)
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
    private func scores(from: String, to: String, sources: Sources, store: WhoopStore,
                               calendar: Calendar) async throws -> Scores {
        let oldest = WeeklyDigestEngine.addDays(from, -Loader.hrvBaselineDays)
        guard let oldestTs = WeeklyDigestLoader.dayStart(oldest, calendar),
              let newestTs = WeeklyDigestLoader.dayStart(to, calendar) else { throw ReadFailed() }
        let lo = oldestTs - 86_400, hi = newestTs + 2 * 86_400
        let rawIds = try rawIds(store: store, sources: sources)
        let computedSleeps = try await sleepBlocks(rawIds.map { $0 + "-noop" }, store: store, from: lo, to: hi)
        let sleeps = SleepMerge.fillingGaps(
            mergedSleeps(imported: try await sleepBlocks(rawIds, store: store, from: lo, to: hi),
                         computed: computedSleeps),
            history: try await sleepBlocks(sources.historyReadIds, store: store, from: lo, to: hi),
            endDay: Repository.localEndDayKey)

        let imported = try await dailyRows(sources.importedReadIds, store: store, from: oldest, to: to)
        let computed = try await dailyRows(sources.computedReadIds, store: store, from: oldest, to: to)
        let daily = Repository.foldWearableHistory(
            Repository.mergeDaily(imported: imported, computed: computed,
                                  userEditedDays: Repository.userEditedDays(computedSleeps)),
            history: try await dailyRows(sources.historyReadIds, store: store, from: oldest, to: to))

        let restKey = "sleep_performance"
        let importedRestIds = sources.importedReadIds
            + (WearableHistory.seriesKeyAllowed(restKey) ? sources.historyReadIds : [])
        return Scores(
            daily: Dictionary(daily.map { ($0.day, $0) }, uniquingKeysWith: { _, b in b }),
            importedRest: try await series(restKey, ids: importedRestIds, store: store, from: from, to: to),
            computedRest: try await series(restKey, ids: sources.computedReadIds, store: store, from: from, to: to),
            sleeps: sleeps)
    }

    private func dailyRows(_ ids: [String], store: WhoopStore,
                                  from: String, to: String) async throws -> [DailyMetric] {
        var lists: [[DailyMetric]] = []
        for id in ids { lists.append(try await store.dailyMetrics(deviceId: id, from: from, to: to)) }
        return Repository.coalesceUnion(lists)
    }

    /// One value per day, the earlier id winning.
    private func series(_ key: String, ids: [String], store: WhoopStore,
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

    private func sleepBlocks(_ ids: [String], store: WhoopStore,
                                    from: Int, to: Int) async throws -> [CachedSleepSession] {
        var blocks: [CachedSleepSession] = []
        for id in ids { blocks += try await store.sleepSessions(deviceId: id, from: from, to: to, limit: 4000) }
        return Repository.dedupBlocks(blocks)
    }

    /// Imported blocks, plus the computed ones that overlap none of them: a union of the two would
    /// lengthen the night wherever their bounds differ. A hand-edited computed block replaces the import
    /// it overlaps, so a trimmed night stays trimmed.
    private func mergedSleeps(imported: [CachedSleepSession],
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
    private func rawIds(store: WhoopStore, sources: Sources) throws -> [String] {
        let whoops = try DeviceRegistryStore(dbQueue: store.registryWriter).all()
            .filter { $0.brand.caseInsensitiveCompare("WHOOP") == .orderedSame }.map(\.id)
        return Repository.rawWhoopSourceIds(activeDeviceId: sources.deviceId, registeredWhoopIds: whoops)
    }

    // MARK: - One day

    private struct ReadFailed: Error {}

    /// Compute one day and bring its stored rows into line with the answer. When a read fails, nothing is
    /// written or removed. Without `needsSeries`, a day whose inputs and stored figures both match the record
    /// is left as it is and answers nil.
    private func update(_ key: String, scores: Scores, sources: Sources, store: WhoopStore, maxHR: Double,
                        now: Date, calendar: Calendar, needsSeries: Bool) async -> BodyBatteryEngine.Result? {
        do {
            guard let from = WeeklyDigestLoader.dayStart(key, calendar) else { return nil }
            let start = Date(timeIntervalSince1970: TimeInterval(from))
            let end = min(nextDayStart(start, calendar), Int(now.timeIntervalSince1970))
            let ids = try rawIds(store: store, sources: sources)
            var worn = false
            for id in ids where !worn && end > from {
                worn = try await store.hasHrInWindow(deviceId: id, from: from, to: end - 1)
            }
            guard worn else {
                memos[key] = nil
                forget(key)
                try await persist([:], day: key, store: store)
                return nil
            }

            let daily = scores.daily[key]
            let rest = scores.rest(key)
            let hrvRatio = scores.hrvRatio(key)
            let previous = WeeklyDigestEngine.addDays(key, -1)
            let previousEnd = try await store.metricSeries(deviceId: Loader.computedId, key: Loader.endKey,
                                                           from: previous, to: previous).last?.value
            let sleeps = scores.sleeps.filter { $0.startTs >= from - 86_400 && $0.startTs <= end }
                .map { BodyBatteryEngine.SleepSpan(start: $0.effectiveStartTs, end: $0.endTs) }
            let tz = calendar.timeZone.secondsFromGMT(for: start)

            // Every raw stream the engine reads (an offload commits HR before R-R and motion), then every
            // other input that can move. The end moves the series by whole slots.
            var streams: [String] = []
            for id in ids {
                try Task.checkCancellation()
                let hr = try await store.hrFingerprint(deviceId: id, from: from, to: end - 1)
                let others = try await store.dayStreamFingerprint(deviceId: id, from: from, to: end - 1)
                streams.append("\(id):\(hr.count):\(hr.maxTs):\(others)")
            }
            let signature = (streams + ["\(from)", "\((end - from) / BodyBatteryEngine.slotSeconds)", "\(tz)",
                                        "\(daily?.recovery ?? -1)", "\(rest ?? -1)", "\(previousEnd ?? -1)",
                                        "\(hrvRatio ?? -1)", "\(daily?.restingHr ?? -1)", "\(maxHR)",
                                        sleeps.map { "\($0.start)-\($0.end)" }.joined(separator: ",")])
                .joined(separator: "|")

            if let memo = memos[key], memo.signature == signature {
                try await persist(Self.figures(memo.result), day: key, store: store)
                return memo.result
            }
            if !needsSeries, let banked = banked(key), banked.signature == signature,
               try await stored(key, store: store) == banked.figures {
                return nil
            }

            try Task.checkCancellation()
            let hr = try await Repository.hrUnion(store: store, deviceId: sources.deviceId, ids: ids,
                                                  from: from, to: end - 1, limit: 200_000, strict: true)
            // The rows are there, so an empty read is a failed one.
            guard !hr.isEmpty else { throw ReadFailed() }
            let rr = try await Repository.rrUnion(store: store, deviceId: sources.deviceId, ids: ids,
                                                  from: from, to: end - 1, limit: 200_000, strict: true)
            let gravity = try await Repository.gravityUnion(store: store, ids: ids, from: from, to: end - 1,
                                                            limit: 200_000, strict: true)
            try Task.checkCancellation()
            let charge = daily?.recovery
            let restingHR = daily?.restingHr.map(Double.init) ?? StrainScorer.defaultRestingHR
            let result = await runUnescalated {
                BodyBatteryEngine.computeFromStreams(BodyBatteryEngine.Inputs(
                    dayStartTs: from, endTs: end, charge: charge, rest: rest, previousEnd: previousEnd,
                    hrvRatio: hrvRatio, sleeps: sleeps, hr: hr, gravity: gravity,
                    restingHR: restingHR, maxHR: maxHR), rr: rr, tzOffsetSeconds: tz)
            }
            daysScored += 1
            memos[key] = Memo(signature: signature, result: result)
            // A cancelled task writes nothing; the memo spares the next one the compute.
            try Task.checkCancellation()
            let figures = Self.figures(result)
            try await persist(figures, day: key, store: store)
            bank(key, Banked(signature: signature, figures: figures))
            return result
        } catch {
            return nil
        }
    }

    private static func figures(_ result: BodyBatteryEngine.Result?) -> [String: Double] {
        guard let r = result else { return [:] }
        var out = [Loader.chargedKey: r.charged, Loader.drainedKey: r.drained, Loader.endKey: r.endLevel]
        out[Loader.rechargeKey] = r.overnightRecharge
        return out
    }

    private func stored(_ day: String, store: WhoopStore) async throws -> [String: Double] {
        var out: [String: Double] = [:]
        for key in [Loader.chargedKey, Loader.drainedKey, Loader.endKey, Loader.rechargeKey] {
            out[key] = try await store.metricSeries(deviceId: Loader.computedId, key: key,
                                                    from: day, to: day).first?.value
        }
        return out
    }

    /// Write the day's figures that differ from the stored ones, and remove the ones an earlier computation
    /// left that this one no longer has.
    private func persist(_ figures: [String: Double], day: String, store: WhoopStore) async throws {
        let old = try await stored(day, store: store)
        let points = figures.filter { old[$0.key] != $0.value }
            .map { MetricPoint(day: day, key: $0.key, value: $0.value) }
        if !points.isEmpty {
            _ = try await store.upsertMetricSeries(points, deviceId: Loader.computedId)
            rowsWritten += points.count
        }
        for key in old.keys where figures[key] == nil {
            rowsWritten += try await store.deleteMetricSeriesPoint(deviceId: Loader.computedId, day: day, key: key)
        }
    }

    // MARK: - Launch record

    private func loadedLedger() -> Ledger {
        if let ledger { return ledger }
        let read = UserDefaults.standard.data(forKey: ledgerKey)
            .flatMap { try? JSONDecoder().decode(Ledger.self, from: $0) }
        let current = read?.build == Self.build ? read! : Ledger(build: Self.build, days: [:])
        ledger = current
        return current
    }

    private func banked(_ day: String) -> Banked? { loadedLedger().days[day] }

    private func bank(_ day: String, _ entry: Banked) {
        var next = loadedLedger()
        guard next.days[day] != entry else { return }
        next.days[day] = entry
        save(next)
    }

    private func forget(_ day: String) {
        var next = loadedLedger()
        guard next.days.removeValue(forKey: day) != nil else { return }
        save(next)
    }

    private func save(_ next: Ledger) {
        var next = next
        // Day keys sort by date; a pass only ever asks about the most recent ones.
        for day in next.days.keys.sorted().dropLast(Loader.passDays * 2) { next.days[day] = nil }
        ledger = next
        if let data = try? JSONEncoder().encode(next) { UserDefaults.standard.set(data, forKey: ledgerKey) }
    }

    // MARK: - Registry

    private func activeGarminId(store: WhoopStore, sources: Sources) -> String? {
        let active = (try? DeviceRegistryStore(dbQueue: store.registryWriter).activeDeviceId()) ?? sources.deviceId
        return FusionSource.isGarminWatchId(active) ? active : nil
    }

    private func nextDayStart(_ dayStart: Date, _ calendar: Calendar) -> Int {
        let next = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: dayStart))
        return Int((next ?? dayStart.addingTimeInterval(86_400)).timeIntervalSince1970)
    }
}
