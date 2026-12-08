import Foundation
import GarminCloud
import WhoopProtocol   // Streams / DeviceMetricSample / ParsedValue
import WhoopStore

/// What NOOP keeps of one activity's details besides its series and route, as the payload of one `event` row
/// under "garmin-cloud" (ts = activity start, kind = prefix + activity id). The row is also the "details
/// fetched" marker. No schema change: laps are a JSON string inside the payload.
struct GarminCloudActivityDetails: Equatable {
    var activityId: Int64
    var startTs: Int
    var endTs: Int
    var ascentM: Double?
    var descentM: Double?
    var laps: [GarminLap]

    static let kindPrefix = "GARMIN_ACTIVITY_DETAILS:"
    static func kind(_ activityId: Int64) -> String { kindPrefix + String(activityId) }

    var payloadJSON: String {
        var payload: [String: ParsedValue] = ["endTs": .int(endTs)]
        if let ascentM { payload["ascentM"] = .double(ascentM) }
        if let descentM { payload["descentM"] = .double(descentM) }
        if !laps.isEmpty { payload["laps"] = .string(Self.json(laps)) }
        return Self.json(payload)
    }

    private static func json<T: Encodable>(_ value: T) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return (try? encoder.encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }

    init(activityId: Int64, startTs: Int, endTs: Int, ascentM: Double?, descentM: Double?, laps: [GarminLap]) {
        self.activityId = activityId
        self.startTs = startTs
        self.endTs = endTs
        self.ascentM = ascentM
        self.descentM = descentM
        self.laps = laps
    }

    init?(_ event: WhoopEvent) {
        guard event.kind.hasPrefix(Self.kindPrefix),
              let id = Int64(event.kind.dropFirst(Self.kindPrefix.count)) else { return nil }
        func number(_ key: String) -> Double? {
            switch event.payload[key] {
            case .double(let v): return v
            case .int(let v): return Double(v)
            default: return nil
            }
        }
        var laps: [GarminLap] = []
        if case .string(let text) = event.payload["laps"] {
            laps = (try? JSONDecoder().decode([GarminLap].self, from: Data(text.utf8))) ?? []
        }
        self.init(activityId: id, startTs: event.ts, endTs: number("endTs").map { Int($0) } ?? event.ts,
                  ascentM: number("ascentM"), descentM: number("descentM"), laps: laps)
    }

    /// The stored details that describe the workout window `from`...`to`: the activity covering most of it,
    /// provided they share at least half of the longer of the two.
    static func covering(from: Int, to: Int, in store: WhoopStore) async -> GarminCloudActivityDetails? {
        let events = (try? await store.events(deviceId: GarminCloudWriter.deviceId,
                                              from: from - 86_400, to: to, limit: 500)) ?? []
        func overlap(_ d: GarminCloudActivityDetails) -> Int { min(to, d.endTs) - max(from, d.startTs) }
        return events.compactMap(GarminCloudActivityDetails.init)
            .filter { overlap($0) > 0 && overlap($0) * 2 >= max(to - from, $0.endTs - $0.startTs) }
            .max { overlap($0) < overlap($1) }
    }
}

/// Fetches each activity's details once, a few per Sync, newest first, one request at a time.
enum GarminCloudDetailSync {
    /// Activities asked for per Sync (three requests each); the rest wait for the next one.
    static let budget = 10
    /// Cursor: absent until details have ever been fetched, then the start of the oldest activity still
    /// waiting, or 0 when none is.
    static let pendingCursor = "garminCloud.detailsPendingSince"
    static let sampleSource = "garmin-connect"
    /// Cursor prefix + activity id: the Syncs in which that activity's fetch failed.
    static let failuresCursorPrefix = "garminCloud.detailsFailures."
    /// After this many the activity is settled with empty details, so it cannot hold up the budget for ever.
    static let maxFailures = 3

    struct Outcome {
        var fetched = 0
        /// The start of the oldest listed activity still without details, or 0.
        var pendingSince = 0
        /// What stopped or skipped a fetch; the workouts themselves are unaffected.
        var error: Error?
    }

    /// The day the activity list has to reach back to so every waiting activity is listed again; nil when
    /// nothing older than the normal window is waiting.
    static func listFrom(store: WhoopStore, now: Date, calendar: Calendar = .current) async throws -> String? {
        let since: Int
        switch try await store.cursor(pendingCursor) {
        case .some(0):
            return nil
        case .some(let ts):
            since = ts
        case .none:
            // First run with details: reach every activity already imported. One merged into another source's
            // row left no cloud row, only its Training Effect or that day's VO2max.
            var stored = try await store.workouts(deviceId: GarminCloudWriter.deviceId, from: 0,
                                                  to: Int.max / 2, limit: Int.max / 2).map(\.startTs)
            for kind in [DeviceMetricKind.aerobicTrainingEffect, .anaerobicTrainingEffect] {
                stored += try await store.deviceMetricSamples(deviceId: GarminCloudWriter.deviceId, kind: kind,
                                                              from: 0, to: Int.max / 2, limit: 1).map(\.ts)
            }
            let window = Int(now.timeIntervalSince1970) - GarminCloudSync.backfillDays * 86_400
            since = min(window, stored.min() ?? window)
            let vo2Day = try await store.metricSeries(deviceId: GarminCloudWriter.deviceId, key: "vo2max",
                                                      from: "0000-01-01", to: "9999-12-31").first?.day
            let day = dayBefore(since)
            return min(day, vo2Day ?? day)
        }
        return dayBefore(since)
    }

    /// A day earlier: Garmin filters by the activity's own local day.
    private static func dayBefore(_ ts: Int) -> String {
        Repository.localDayKey(Date(timeIntervalSince1970: TimeInterval(ts - 86_400)))
    }

    /// `fetch` is `GarminAPI.activityDetail`, which already refreshes the token and backs off on 429; a
    /// rate limit that outlasts that, a cancellation or a network failure ends this run. Throws only when the
    /// session is gone or the store fails. `pendingCursor` is written before the first fetch, so a run that is
    /// killed or throws still leaves every waiting activity within reach.
    static func run(_ activities: [GarminActivity], into store: WhoopStore,
                    dismissed: [(start: Int, end: Int)] = [], budget: Int = budget,
                    fetch: (Int64) async throws -> GarminActivityDetail) async throws -> Outcome {
        var outcome = Outcome()
        let events = try await store.events(deviceId: GarminCloudWriter.deviceId, from: 0, to: Int.max / 2,
                                            limit: Int.max / 2)
        // The start is part of the key, so an activity retimed at Garmin is fetched again for its new time.
        let done = Set(events.map { "\($0.ts) \($0.kind)" })
        var seen = Set<Int64>()
        var waiting = activities
            .filter { seen.insert($0.id).inserted
                && !done.contains("\($0.startTs) \(GarminCloudActivityDetails.kind($0.id))") }
            .sorted { ($0.startTs, $0.id) > ($1.startTs, $1.id) }
        try await store.setCursor(pendingCursor, waiting.map(\.startTs).min() ?? 0)

        for activity in waiting.prefix(budget) {
            if Task.isCancelled { break }
            let detail: GarminActivityDetail
            do {
                detail = try await fetch(activity.id)
            } catch GarminCloudError.notSignedIn {
                throw GarminCloudError.notSignedIn
            } catch GarminCloudError.http(let status) where status == 404 || status == 410 {
                // Gone at Garmin: nothing will ever come, so do not ask again.
                detail = GarminActivityDetail()
            } catch {
                outcome.error = error
                if Task.isCancelled || error is CancellationError || error is URLError
                    || (error as? GarminCloudError) == .rateLimited { break }
                let key = failuresCursorPrefix + String(activity.id)
                let failures = (try await store.cursor(key) ?? 0) + 1
                try await store.setCursor(key, failures)
                if failures < maxFailures { continue }
                detail = GarminActivityDetail()
            }
            // Signed out while fetching: store nothing.
            if Task.isCancelled { break }
            try await persist(detail, of: activity, into: store, dismissed: dismissed)
            outcome.fetched += 1
            waiting.removeAll { $0.id == activity.id }
        }
        outcome.pendingSince = waiting.map(\.startTs).min() ?? 0
        try await store.setCursor(pendingCursor, outcome.pendingSince)
        return outcome
    }

    /// Stores one activity's details. Writing the same details again changes nothing. The marker goes last,
    /// so an interrupted write is fetched again.
    static func persist(_ detail: GarminActivityDetail, of activity: GarminActivity, into store: WhoopStore,
                        dismissed: [(start: Int, end: Int)] = []) async throws {
        let targets = try await workouts(for: activity, in: store, dismissed: dismissed)
        var samples = samples(detail)

        // Training Effect the list entry did not carry arrives with the summary, stamped as the writer does.
        let others = targets.filter { $0.deviceId != GarminCloudWriter.deviceId }.map(\.row)
        let match = GarminCloudWriter.shown(others, cloud: GarminCloudWriter.row(activity))
        let sampleTs = max(activity.startTs, match.map { others[$0].startTs } ?? activity.startTs)
        for (kind, value) in [(DeviceMetricKind.aerobicTrainingEffect, detail.summary.aerobicTE),
                              (.anaerobicTrainingEffect, detail.summary.anaerobicTE)] {
            guard let value else { continue }
            let have = try await store.deviceMetricSamples(deviceId: GarminCloudWriter.deviceId, kind: kind,
                                                           from: activity.startTs, to: activity.endTs, limit: 1)
            if have.isEmpty {
                samples.append(DeviceMetricSample(ts: sampleTs, kind: kind, value: value, source: sampleSource))
            }
        }
        if !samples.isEmpty {
            _ = try await store.insert(Streams(deviceMetric: samples), deviceId: GarminCloudWriter.deviceId)
        }

        // Gaps the activity list left, filled from the summary.
        let summary = detail.summary
        let totals = WorkoutRow(
            startTs: activity.startTs, endTs: activity.endTs, sport: "", source: GarminCloudWriter.deviceId,
            durationS: summary.durationS, energyKcal: summary.calories, avgHr: summary.avgHr, maxHr: summary.maxHr,
            strain: nil, distanceM: summary.distanceM, zonesJSON: nil, notes: nil, steps: nil)
        for (deviceId, row) in targets {
            let filled = GarminCloudWriter.enriched(row, from: totals)
            if filled != row { try await store.upsertWorkouts([filled], deviceId: deviceId) }
        }
        if let route = route(detail.track) {
            try await GarminCloudWriter.fillRoute(route, on: targets.map(\.row), in: store)
        }

        let record = GarminCloudActivityDetails(
            activityId: activity.id, startTs: activity.startTs, endTs: activity.endTs,
            ascentM: summary.ascentM, descentM: summary.descentM, laps: detail.laps)
        try await store.recordEvent(deviceId: GarminCloudWriter.deviceId, ts: activity.startTs,
                                    kind: GarminCloudActivityDetails.kind(activity.id),
                                    payloadJSON: record.payloadJSON)
    }

    static func samples(_ detail: GarminActivityDetail) -> [DeviceMetricSample] {
        var out: [DeviceMetricSample] = []
        func add(_ ts: Int, _ kind: DeviceMetricKind, _ value: Double?) {
            if let value { out.append(DeviceMetricSample(ts: ts, kind: kind, value: value, source: sampleSource)) }
        }
        for p in detail.series {
            add(p.ts, .activityHrBpm, p.hr.map(Double.init))
            add(p.ts, .speedMps, p.speedMps)
            add(p.ts, .cadence, p.cadence)
            add(p.ts, .altitudeM, p.elevationM)
            add(p.ts, .powerW, p.powerW)
        }
        return out
    }

    /// The GPS track as a stored route, or nil for fewer than two positions (an indoor activity). Garmin
    /// gives no horizontal accuracy, so the points carry -1 and never reach the HealthKit or Shortcuts exports.
    /// A position without a time carries 0.
    static func route(_ track: [GarminTrackPoint]) -> WorkoutRoute? {
        guard track.count >= 2 else { return nil }
        let path = track.map { RouteMath.LatLng($0.lat, $0.lon) }
        let points = track.map {
            WorkoutRoutePoint(lat: $0.lat, lon: $0.lon, accuracyM: -1, tMs: $0.tMs ?? 0, eleM: $0.elevationM)
        }
        return WorkoutRoute(polyline: RouteMath.encode(path), distanceM: RouteMath.totalMeters(path),
                            points: points)
    }

    /// The stored workouts that are this activity: its own cloud row, and every other source's row it matches.
    static func workouts(for activity: GarminActivity, in store: WhoopStore,
                         dismissed: [(start: Int, end: Int)]) async throws -> [(deviceId: String, row: WorkoutRow)] {
        let cloud = GarminCloudWriter.row(activity)
        var out: [(deviceId: String, row: WorkoutRow)] = []
        var ownDuplicates: [(deviceId: String, row: WorkoutRow)] = []
        for id in try await store.workoutDeviceIds() {
            for row in try await store.workouts(deviceId: id, from: activity.startTs - 86_400,
                                                to: activity.endTs + 86_400, limit: Int.max / 2) {
                if id == GarminCloudWriter.deviceId {
                    if row.notes == cloud.notes {
                        out.append((id, row))
                    } else if GarminCloudWriter.matches(row, cloud) {
                        ownDuplicates.append((id, row))
                    }
                } else if !WorkoutSource.isDismissed(row, spans: dismissed),
                          GarminCloudWriter.matches(row, cloud) {
                    out.append((id, row))
                }
            }
        }
        // A second upload of one session has no row of its own: its details go to the first one's.
        return out.isEmpty ? ownDuplicates : out
    }
}
