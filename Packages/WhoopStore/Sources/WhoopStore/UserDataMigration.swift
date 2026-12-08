import Foundation
import GRDB

/// Moves the user data that lived in UserDefaults into the v51 tables.
///
/// Runs after every store open, not once behind a "done" flag: restoring a backup made before v51 brings a
/// database without these values, and whatever this install still holds in UserDefaults has to reach it.
/// Each key is removed only after its values are committed, and a value that cannot be decoded keeps its
/// key, so nothing is dropped unread (the route map is cut down to the entries it could not read). With no legacy key left the only work is attaching unmatched routes.
public enum UserDataMigration {

    public static let routesKey = "noop.workoutRoutes"
    public static let routePointsPrefix = "noop.workoutRoutePoints."
    public static let dismissedSleepKey = "sleep.dismissedSessions"
    public static let dismissedWorkoutKey = "workouts.dismissedDetected"
    public static let dismissedSuggestionKey = "workouts.autoDetectDismissed"
    public static let caffeineKey = "caffeine.intakes"
    public static let hydrationPrefix = "noop.hydrationEntries."
    public static let momentsKey = "moments"
    public static let sleepMarksKey = "sleepMarks"

    /// The legacy UserDefaults lists carried no device id; their rows take the canonical computed one.
    static let legacyDeviceId = "my-whoop" + DeviceRegistryStore.computedSuffix

    private struct LegacyRoute: Decodable { let polyline: String }
    private struct LegacyIntake: Decodable { let id: UUID; let at: Date; let mg: Double?; let externalId: String? }
    private struct LegacyDrink: Decodable { let id: UUID; let amountMl: Int; let loggedAt: Date }

    public static func run(store: WhoopStore, defaults: UserDefaults = .standard) throws {
        var done: [String] = []
        var remainingRoutes: Data?
        try store.registryWriter.write { db in
            done = []
            remainingRoutes = try migrateRoutes(db, defaults, &done)
            for (key, table) in [(dismissedSleepKey, "dismissedSleep"),
                                 (dismissedWorkoutKey, "dismissedWorkout"),
                                 (dismissedSuggestionKey, "dismissedSuggestion")] {
                guard let tokens = defaults.stringArray(forKey: key) else { continue }
                for span in DismissedSleepSpans.windows(from: tokens) {
                    try insertSpan(db, table: table, start: span.start, end: span.end)
                }
                done.append(key)
            }
            if let data = defaults.data(forKey: caffeineKey),
               let intakes = try? JSONDecoder().decode([LegacyIntake].self, from: data) {
                for i in intakes {
                    try WhoopStore.writeCaffeine(db, CaffeineRow(
                        id: i.id.uuidString, ts: Int(i.at.timeIntervalSince1970), mg: i.mg,
                        externalId: i.externalId))
                }
                done.append(caffeineKey)
            }
            for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(hydrationPrefix) {
                guard let data = defaults.data(forKey: key),
                      let drinks = try? JSONDecoder().decode([LegacyDrink].self, from: data) else { continue }
                let day = String(key.dropFirst(hydrationPrefix.count))
                for d in drinks {
                    try WhoopStore.writeHydration(db, HydrationRow(
                        id: d.id.uuidString, day: day, ts: Int(d.loggedAt.timeIntervalSince1970),
                        amountMl: d.amountMl))
                }
                done.append(key)
            }
            for (key, table) in [(momentsKey, MarkKind.moment), (sleepMarksKey, MarkKind.sleepMark)] {
                guard let times = defaults.array(forKey: key) as? [Double] else { continue }
                for t in times {
                    try db.execute(sql: "INSERT OR IGNORE INTO \(table.rawValue) (ts) VALUES (?)",
                                   arguments: [Int(t)])
                }
                done.append(key)
            }
            try attachUnmatchedRoutes(db)
        }
        // Before the points keys go: a map entry that outlived its points would be read as having none.
        if let remainingRoutes { defaults.set(remainingRoutes, forKey: routesKey) }
        for key in done { defaults.removeObject(forKey: key) }
    }

    /// The sleep and workout tables hold one span per start, so the longer of two is the one kept.
    private static func insertSpan(_ db: Database, table: String, start: Int, end: Int) throws {
        switch table {
        case "dismissedSleep":
            try db.execute(sql: """
                INSERT INTO dismissedSleep (deviceId, startTs, endTs, managementVisible)
                VALUES (?, ?, ?, 1)
                ON CONFLICT(deviceId, startTs) DO UPDATE SET endTs = MAX(endTs, excluded.endTs)
                """, arguments: [legacyDeviceId, start, end])
        case "dismissedWorkout":
            try db.execute(sql: """
                INSERT INTO dismissedWorkout (deviceId, startTs, endTs) VALUES (?, ?, ?)
                ON CONFLICT(deviceId, startTs) DO UPDATE SET endTs = MAX(endTs, excluded.endTs)
                """, arguments: [legacyDeviceId, start, end])
        default:
            try db.execute(sql: "INSERT OR IGNORE INTO dismissedSuggestion (startTs, endTs) VALUES (?, ?)",
                           arguments: [start, end])
        }
    }

    /// The legacy map is `["<startTs>|<sport>": {polyline, …}]` with each route's points under their own
    /// key, or, from the builds before that split, inline as `points`.
    ///
    /// Returns the map to write back when some entries could not be read: only those, so a later run
    /// cannot redo the others (their points keys are gone, and their workouts may have been deleted).
    private static func migrateRoutes(_ db: Database, _ defaults: UserDefaults,
                                      _ done: inout [String]) throws -> Data? {
        guard let data = defaults.data(forKey: routesKey),
              let map = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        var unreadable: [String: Any] = [:]
        for (key, value) in map {
            let parts = key.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2, let startTs = Int(parts[0]),
                  let entry = value as? [String: Any], let polyline = entry["polyline"] as? String,
                  !polyline.isEmpty else {
                unreadable[key] = value
                continue
            }
            let sport = String(parts[1])
            let pointsKey = routePointsPrefix + key
            let keyed = defaults.data(forKey: pointsKey).flatMap { String(data: $0, encoding: .utf8) }
            let points = try keyed ?? inlinePoints(entry)
            try adoptRoute(db, StoredRoute(startTs: startTs, sport: sport, polyline: polyline, pointsJSON: points))
            if keyed != nil { done.append(pointsKey) }
        }
        guard !unreadable.isEmpty else {
            done.append(routesKey)
            return nil
        }
        return unreadable.count < map.count ? try JSONSerialization.data(withJSONObject: unreadable) : nil
    }

    private static func inlinePoints(_ entry: [String: Any]) throws -> String? {
        guard let points = entry["points"] as? [Any], !points.isEmpty else { return nil }
        return String(data: try JSONSerialization.data(withJSONObject: points), encoding: .utf8)
    }

    /// Store a legacy route. One already stored is newer than the legacy copy and is kept; it only gains
    /// the legacy measurements when it has none for the same path.
    private static func adoptRoute(_ db: Database, _ route: StoredRoute) throws {
        let stored = try Bool.fetchOne(db, sql: """
            SELECT 1 FROM workout WHERE startTs = ? AND sport = ? AND routePolyline IS NOT NULL
            UNION ALL SELECT 1 FROM unmatchedRoute WHERE startTs = ? AND sport = ?
            LIMIT 1
            """, arguments: [route.startTs, route.sport, route.startTs, route.sport]) ?? false
        guard stored else { return try WhoopStore.writeRoute(db, route) }
        for table in ["workout", "unmatchedRoute"] {
            try db.execute(sql: """
                UPDATE \(table) SET routePointsJSON = ?
                WHERE startTs = ? AND sport = ? AND routePolyline = ? AND routePointsJSON IS NULL
                """, arguments: [route.pointsJSON, route.startTs, route.sport, route.polyline])
        }
    }

    /// Move each unmatched route onto its workout row once one exists.
    static func attachUnmatchedRoutes(_ db: Database) throws {
        try db.execute(sql: """
            UPDATE workout SET
                routePolyline = (SELECT u.routePolyline FROM unmatchedRoute u
                                 WHERE u.startTs = workout.startTs AND u.sport = workout.sport),
                routePointsJSON = (SELECT u.routePointsJSON FROM unmatchedRoute u
                                   WHERE u.startTs = workout.startTs AND u.sport = workout.sport)
            WHERE routePolyline IS NULL AND EXISTS (SELECT 1 FROM unmatchedRoute u
                  WHERE u.startTs = workout.startTs AND u.sport = workout.sport)
            """)
        try db.execute(sql: """
            DELETE FROM unmatchedRoute WHERE EXISTS (SELECT 1 FROM workout w
                  WHERE w.startTs = unmatchedRoute.startTs AND w.sport = unmatchedRoute.sport
                    AND w.routePolyline IS NOT NULL)
            """)
    }
}
