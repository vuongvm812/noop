import Foundation
import GarminCloud
import StrandImport
import WhoopProtocol   // Streams / DeviceMetricSample
import WhoopStore

/// What one Garmin Connect sync changed.
struct GarminCloudSummary: Codable, Equatable {
    /// Activities stored as new workouts.
    var newWorkouts = 0
    /// Activities folded into a workout another source (or an earlier upload) already holds.
    var mergedWorkouts = 0
    /// Earlier Garmin Connect rows rewritten because the activity was edited at Garmin.
    var updatedWorkouts = 0
    /// VO2max days stored or changed.
    var vo2Days = 0

    var storedAnything: Bool { newWorkouts + mergedWorkouts + updatedWorkouts + vo2Days > 0 }
}

/// Stores Garmin Connect activities and VO2max under the "garmin-cloud" id.
///
/// A workout is checked against every stored workout from every source. A match is only filled where it has
/// nothing; no value another source recorded is replaced. A Garmin Connect row that another source's session
/// later covers is removed, so the workout is stored once. Re-fetching an activity changes nothing.
enum GarminCloudWriter {
    static let deviceId = WorkoutSource.garminCloudSource

    /// Names the Garmin activity a stored row came from, so an activity retyped or retimed at Garmin
    /// replaces its row instead of adding one.
    static func note(_ activityId: Int64) -> String { "Garmin Connect activity \(activityId)" }

    static func persist(activities: [GarminActivity], vo2: [GarminVo2maxDay], into store: WhoopStore,
                        dismissed: [(start: Int, end: Int)] = []) async throws -> GarminCloudSummary {
        var summary = GarminCloudSummary()
        guard !activities.isEmpty || !vo2.isEmpty else { return summary }
        try register(store)
        try await persistWorkouts(activities, into: store, dismissed: dismissed, summary: &summary)
        try await persistVo2max(vo2, into: store, summary: &summary)
        return summary
    }

    private static func register(_ store: WhoopStore) throws {
        let now = Int(Date().timeIntervalSince1970)
        try DeviceRegistryStore(dbQueue: store.registryWriter).add(PairedDevice(
            id: deviceId, brand: "Garmin", model: "Garmin Connect", sourceKind: .cloudImport,
            capabilities: [], status: .paired, addedAt: now, lastSeenAt: now))
    }

    /// Garmin's type key as a NOOP sport. Garmin splits one sport into many keys ("track_running",
    /// "gravel_cycling") that must match a strap's "Running" or "Cycling". Whole words decide, so
    /// "motorcycling" is not Cycling.
    static func sport(typeKey: String) -> String {
        let key = typeKey.lowercased()
        switch key {
        case "virtual_run": return "Running"
        case "virtual_ride": return "Cycling"
        case "strength_training": return "Strength Training"
        default: break
        }
        switch key.split(separator: "_").last.map(String.init) ?? "" {
        case "running": return "Running"
        case "cycling", "biking", "cycle": return "Cycling"
        case "swimming": return "Swimming"
        case "walking": return "Walking"
        case "hiking": return "Hiking"
        case "rowing": return "Rowing"
        default: return ActivityFileImporter.workoutSport(from: typeKey).replacingOccurrences(of: "_", with: " ")
        }
    }

    /// `WearableImporter.sameWorkout`, also reading a row the Garmin export import filed under a spelling of
    /// the raw type key ("Track_running").
    static func matches(_ other: WorkoutRow, _ cloud: WorkoutRow) -> Bool {
        if WearableImporter.sameWorkout(other, cloud) { return true }
        guard other.sport.contains("_") else { return false }
        let respelled = WorkoutRow(
            startTs: other.startTs, endTs: other.endTs, sport: sport(typeKey: other.sport), source: other.source,
            durationS: other.durationS, energyKcal: other.energyKcal, avgHr: other.avgHr, maxHr: other.maxHr,
            strain: other.strain, distanceM: other.distanceM, zonesJSON: other.zonesJSON, notes: other.notes,
            steps: other.steps)
        return WearableImporter.sameWorkout(respelled, cloud)
    }

    /// True when `other` is a session in its own right that can replace the cloud row: not a detected bout,
    /// and not unnamed where the cloud row names its sport.
    private static func canReplace(_ other: WorkoutRow, cloud: WorkoutRow) -> Bool {
        WorkoutSource.classify(other.source) != .detected
            && (WorkoutSource.sportKey(other.sport) != "activity" || WorkoutSource.sportKey(cloud.sport) == "activity")
    }

    /// Which of the other sources' `rows` matching `cloud` stands for it: the richest that can replace it,
    /// else the richest.
    static func shown(_ rows: [WorkoutRow], cloud: WorkoutRow) -> Int? {
        let replacements = rows.indices.filter { canReplace(rows[$0], cloud: cloud) }
        return (replacements.isEmpty ? Array(rows.indices) : replacements)
            .max { WorkoutSource.richness(rows[$0]) < WorkoutSource.richness(rows[$1]) }
    }

    static func row(_ a: GarminActivity) -> WorkoutRow {
        WorkoutRow(startTs: a.startTs, endTs: a.endTs,
                   sport: sport(typeKey: a.typeKey), source: deviceId,
                   durationS: a.durationS, energyKcal: a.calories, avgHr: a.avgHr, maxHr: a.maxHr,
                   strain: nil, distanceM: a.distanceM, zonesJSON: nil, notes: note(a.id), steps: nil)
    }

    /// `match` with the gaps filled from `fresh`; its identity and every recorded value stay.
    static func enriched(_ match: WorkoutRow, from fresh: WorkoutRow) -> WorkoutRow {
        WorkoutRow(startTs: match.startTs, endTs: match.endTs, sport: match.sport, source: match.source,
                   durationS: match.durationS ?? fresh.durationS, energyKcal: match.energyKcal ?? fresh.energyKcal,
                   avgHr: match.avgHr ?? fresh.avgHr, maxHr: match.maxHr ?? fresh.maxHr, strain: match.strain,
                   distanceM: match.distanceM ?? fresh.distanceM, zonesJSON: match.zonesJSON,
                   notes: match.notes, steps: match.steps)
    }

    private static func persistWorkouts(_ activities: [GarminActivity], into store: WhoopStore,
                                        dismissed: [(start: Int, end: Int)],
                                        summary: inout GarminCloudSummary) async throws {
        guard let first = activities.map(\.startTs).min(), let last = activities.map(\.endTs).max() else { return }
        var others: [(deviceId: String, row: WorkoutRow)] = []
        for id in try await store.workoutDeviceIds() where id != deviceId {
            others += try await store.workouts(deviceId: id, from: first - 86_400, to: last + 86_400,
                                               limit: Int.max / 2)
                .filter { !WorkoutSource.isDismissed($0, spans: dismissed) }
                .map { (id, $0) }
        }
        // The cloud's own rows are read over all time: an activity retimed at Garmin must still be found.
        var own = try await store.workouts(deviceId: deviceId, from: 0, to: Int.max / 2, limit: Int.max / 2)
        var samples: [DeviceMetricSample] = []

        for activity in activities.sorted(by: { ($0.startTs, $0.id) < ($1.startTs, $1.id) }) {
            let fresh = row(activity)
            let mine = own.firstIndex { $0.notes == fresh.notes }
            // The activity as the cloud knows it: this fetch, with gaps kept from its stored row.
            let current = mine.map { index -> WorkoutRow in
                let old = own[index]
                return WorkoutRow(
                    startTs: fresh.startTs, endTs: fresh.endTs, sport: fresh.sport, source: deviceId,
                    durationS: fresh.durationS, energyKcal: fresh.energyKcal ?? old.energyKcal,
                    avgHr: fresh.avgHr ?? old.avgHr, maxHr: fresh.maxHr ?? old.maxHr, strain: old.strain,
                    distanceM: fresh.distanceM ?? old.distanceM, zonesJSON: old.zonesJSON,
                    notes: old.notes, steps: old.steps)
            } ?? fresh
            let candidates = others.indices.filter { matches(others[$0].row, fresh) }
            let replacements = candidates.filter { canReplace(others[$0].row, cloud: fresh) }
            // The richest match is the one shown, so it is the one filled.
            let match = shown(candidates.map { others[$0].row }, cloud: fresh).map { candidates[$0] }

            var sampleTs = activity.startTs
            if let match {
                let (id, stored) = others[match]
                sampleTs = max(sampleTs, stored.startTs)
                let filled = enriched(stored, from: current)
                if filled != stored {
                    try await store.upsertWorkouts([filled], deviceId: id)
                    others[match].row = filled
                    if mine == nil { summary.mergedWorkouts += 1 }
                }
            }

            if let mine {
                let old = own[mine]
                // A deleted row takes its route with it, so it is read first and moved to the survivor.
                func oldRoute() async throws -> WorkoutRoute? {
                    try await store.workoutRoute(startTs: old.startTs, sport: old.sport)
                        .map(WorkoutRoute.init(stored:))
                }
                if !replacements.isEmpty {
                    // Another source now holds this session and was filled above, so the cloud row goes.
                    let route = try await oldRoute()
                    try await store.deleteWorkouts(deviceId: deviceId, sport: old.sport,
                                                   from: old.startTs, to: old.startTs)
                    own.remove(at: mine)
                    if let route { try await fillRoute(route, on: replacements.map { others[$0].row }, in: store) }
                    summary.mergedWorkouts += 1
                } else if current != old {
                    var route: WorkoutRoute?
                    if current.startTs != old.startTs || current.sport != old.sport {
                        route = try await oldRoute()
                        try await store.deleteWorkouts(deviceId: deviceId, sport: old.sport,
                                                       from: old.startTs, to: old.startTs)
                    }
                    try await store.upsertWorkouts([current], deviceId: deviceId)
                    own[mine] = current
                    if let route { try await fillRoute(route, on: [current], in: store) }
                    summary.updatedWorkouts += 1
                }
            } else if match == nil {
                // A second upload of the same session (watch and bike computer) is one workout.
                if own.contains(where: { WearableImporter.sameWorkout($0, fresh) }) { continue }
                try await store.upsertWorkouts([fresh], deviceId: deviceId)
                own.append(fresh)
                summary.newWorkouts += 1
            }

            // Training Effect is a reference value the workout detail reads back over the workout window.
            for (kind, value) in [(DeviceMetricKind.aerobicTrainingEffect, activity.aerobicTE),
                                  (.anaerobicTrainingEffect, activity.anaerobicTE)] {
                if let value {
                    samples.append(DeviceMetricSample(ts: sampleTs, kind: kind, value: value,
                                                      source: GarminExportJson.sourceSummary))
                }
            }
        }
        if !samples.isEmpty { _ = try await store.insert(Streams(deviceMetric: samples), deviceId: deviceId) }
    }

    /// Gives each of `rows` the route, unless that workout already has one: a recorded route is never
    /// replaced. The rows must already be stored.
    static func fillRoute(_ route: WorkoutRoute, on rows: [WorkoutRow], in store: WhoopStore) async throws {
        for row in rows where try await store.workoutRoute(startTs: row.startTs, sport: row.sport) == nil {
            try await store.setWorkoutRoutes([route.stored(startTs: row.startTs, sport: row.sport)])
        }
    }

    private static func persistVo2max(_ days: [GarminVo2maxDay], into store: WhoopStore,
                                      summary: inout GarminCloudSummary) async throws {
        let stored = try await store.metricSeries(deviceId: deviceId, key: "vo2max",
                                                  from: "0000-01-01", to: "9999-12-31")
        let have = Dictionary(stored.map { ($0.day, $0.value) }, uniquingKeysWith: { _, b in b })
        let changed = days.compactMap { d -> MetricPoint? in
            guard let v = d.value, have[d.day] != v else { return nil }
            return MetricPoint(day: d.day, key: "vo2max", value: v)
        }
        guard !changed.isEmpty else { return }
        try await store.upsertMetricSeries(changed, deviceId: deviceId)
        summary.vo2Days = changed.count
    }
}
