import Foundation
import GRDB

// MARK: - v51 user data: GPS routes, dismissals, caffeine, drinks, moments, sleep marks
//
// Everything here used to live in UserDefaults, which a `.noopbak` does not carry. The tables travel with
// the database file.

/// A workout's stored GPS route.
public struct StoredRoute: Equatable, Sendable {
    public let startTs: Int
    public let sport: String
    /// Precision-5 encoded polyline.
    public let polyline: String
    /// Per-fix measurements as the recorder encoded them, or nil when none were captured.
    public let pointsJSON: String?

    public init(startTs: Int, sport: String, polyline: String, pointsJSON: String?) {
        self.startTs = startTs; self.sport = sport; self.polyline = polyline; self.pointsJSON = pointsJSON
    }
}

public struct CaffeineRow: Equatable, Sendable {
    public let id: String
    public let ts: Int
    public let mg: Double?
    public let externalId: String?

    public init(id: String, ts: Int, mg: Double?, externalId: String?) {
        self.id = id; self.ts = ts; self.mg = mg; self.externalId = externalId
    }
}

public struct HydrationRow: Equatable, Sendable {
    public let id: String
    public let day: String
    public let ts: Int
    public let amountMl: Int

    public init(id: String, day: String, ts: Int, amountMl: Int) {
        self.id = id; self.day = day; self.ts = ts; self.amountMl = amountMl
    }
}

/// The two instant-marker lists.
public enum MarkKind: String, Sendable {
    case moment, sleepMark
}

extension WhoopStore {

    // MARK: Routes
    //
    // A route is matched to a workout on EXACT start second + sport, across every device id: the rule the
    // UserDefaults route store used, so a migrated route lands on the row that was already drawing it.

    /// Store routes, each onto every workout row with its start and sport. A route that matches no row is
    /// kept in `unmatchedRoute`. An empty polyline is ignored.
    public func setWorkoutRoutes(_ routes: [StoredRoute]) async throws {
        try syncWrite { db in
            for route in routes { try Self.writeRoute(db, route) }
        }
    }

    static func writeRoute(_ db: Database, _ route: StoredRoute) throws {
        guard !route.polyline.isEmpty else { return }
        try db.execute(sql: """
            UPDATE workout SET routePolyline = ?, routePointsJSON = ? WHERE startTs = ? AND sport = ?
            """, arguments: [route.polyline, route.pointsJSON, route.startTs, route.sport])
        if db.changesCount > 0 {
            try db.execute(sql: "DELETE FROM unmatchedRoute WHERE startTs = ? AND sport = ?",
                           arguments: [route.startTs, route.sport])
        } else {
            try db.execute(sql: """
                INSERT OR REPLACE INTO unmatchedRoute (startTs, sport, routePolyline, routePointsJSON)
                VALUES (?, ?, ?, ?)
                """, arguments: [route.startTs, route.sport, route.polyline, route.pointsJSON])
        }
    }

    /// The route of the workout at (startTs, sport), from its row or from the unmatched list.
    public func workoutRoute(startTs: Int, sport: String) async throws -> StoredRoute? {
        try syncRead { db in
            try Row.fetchOne(db, sql: """
                SELECT routePolyline, routePointsJSON FROM workout
                WHERE startTs = ? AND sport = ? AND routePolyline IS NOT NULL
                UNION ALL
                SELECT routePolyline, routePointsJSON FROM unmatchedRoute WHERE startTs = ? AND sport = ?
                LIMIT 1
                """, arguments: [startTs, sport, startTs, sport])
                .map { StoredRoute(startTs: startTs, sport: sport,
                                   polyline: $0["routePolyline"], pointsJSON: $0["routePointsJSON"]) }
        }
    }

    /// Routes that carry per-fix measurements, newest workout first. A route with a negative accuracy
    /// (downloaded from another service, which gives none) is left out, so it never takes a place in `limit`.
    public func measuredRoutes(limit: Int) async throws -> [StoredRoute] {
        try syncRead { db in
            try Row.fetchAll(db, sql: """
                SELECT startTs, sport, routePolyline, routePointsJSON FROM workout
                WHERE routePolyline IS NOT NULL AND routePointsJSON IS NOT NULL
                  AND routePointsJSON NOT LIKE '%accuracyM_:-%'
                UNION
                SELECT startTs, sport, routePolyline, routePointsJSON FROM unmatchedRoute
                WHERE routePointsJSON IS NOT NULL AND routePointsJSON NOT LIKE '%accuracyM_:-%'
                ORDER BY startTs DESC LIMIT ?
                """, arguments: [limit])
                .map { StoredRoute(startTs: $0["startTs"], sport: $0["sport"],
                                   polyline: $0["routePolyline"], pointsJSON: $0["routePointsJSON"]) }
        }
    }

    /// Forget an unmatched route. A matched route goes with its workout row.
    public func removeUnmatchedRoute(startTs: Int, sport: String) async throws {
        try syncWrite { db in
            try db.execute(sql: "DELETE FROM unmatchedRoute WHERE startTs = ? AND sport = ?",
                           arguments: [startTs, sport])
        }
    }

    // MARK: Dismissals ("startTs:endTs" tokens, the shape the app's span parsers read)

    public func dismissedSleepTokens() async throws -> [String] {
        try tokens("SELECT startTs, endTs FROM dismissedSleep ORDER BY endTs, startTs")
    }

    public func addDismissedSleep(deviceId: String, startTs: Int, endTs: Int) async throws {
        try syncWrite { db in
            try db.execute(sql: """
                INSERT OR REPLACE INTO dismissedSleep (deviceId, startTs, endTs, managementVisible)
                VALUES (?, ?, ?, 1)
                """, arguments: [deviceId, startTs, endTs])
        }
    }

    public func removeDismissedSleep(startTs: Int, endTs: Int) async throws {
        try syncWrite { db in
            try db.execute(sql: "DELETE FROM dismissedSleep WHERE startTs = ? AND endTs = ?",
                           arguments: [startTs, endTs])
        }
    }

    public func dismissedWorkoutTokens() async throws -> [String] {
        try tokens("SELECT startTs, endTs FROM dismissedWorkout ORDER BY startTs")
    }

    public func addDismissedWorkout(deviceId: String, startTs: Int, endTs: Int) async throws {
        try syncWrite { db in
            try db.execute(sql: """
                INSERT OR REPLACE INTO dismissedWorkout (deviceId, startTs, endTs) VALUES (?, ?, ?)
                """, arguments: [deviceId, startTs, endTs])
        }
    }

    public func dismissedSuggestionTokens() async throws -> [String] {
        try tokens("SELECT startTs, endTs FROM dismissedSuggestion ORDER BY endTs, startTs")
    }

    /// Record a dismissed suggestion, then drop the ones detection can no longer raise again: ended before
    /// `cutoffTs`, or beyond the `keep` newest. Android twin: `AutoWorkoutPrefs.prune`.
    public func addDismissedSuggestion(startTs: Int, endTs: Int, cutoffTs: Int, keep: Int) async throws {
        try syncWrite { db in
            try db.execute(sql: "INSERT OR IGNORE INTO dismissedSuggestion (startTs, endTs) VALUES (?, ?)",
                           arguments: [startTs, endTs])
            try db.execute(sql: "DELETE FROM dismissedSuggestion WHERE endTs < ?", arguments: [cutoffTs])
            try db.execute(sql: """
                DELETE FROM dismissedSuggestion WHERE rowid NOT IN
                    (SELECT rowid FROM dismissedSuggestion ORDER BY endTs DESC LIMIT ?)
                """, arguments: [keep])
        }
    }

    private func tokens(_ sql: String) throws -> [String] {
        try syncRead { db in
            try Row.fetchAll(db, sql: sql).map { "\($0["startTs"] as Int):\($0["endTs"] as Int)" }
        }
    }

    // MARK: Caffeine

    /// Intakes at or after `since`, newest first.
    public func caffeineIntakes(since: Int) async throws -> [CaffeineRow] {
        try syncRead { db in
            try Row.fetchAll(db, sql: """
                SELECT id, ts, mg, externalId FROM caffeineIntake WHERE ts >= ? ORDER BY ts DESC, id
                """, arguments: [since])
                .map { CaffeineRow(id: $0["id"], ts: $0["ts"], mg: $0["mg"], externalId: $0["externalId"]) }
        }
    }

    public func upsertCaffeine(_ rows: [CaffeineRow]) async throws {
        try syncWrite { db in
            for row in rows { try Self.writeCaffeine(db, row) }
        }
    }

    static func writeCaffeine(_ db: Database, _ row: CaffeineRow) throws {
        try db.execute(sql: "INSERT OR REPLACE INTO caffeineIntake (id, ts, mg, externalId) VALUES (?, ?, ?, ?)",
                       arguments: [row.id, row.ts, row.mg, row.externalId])
    }

    public func deleteCaffeine(ids: [String]) async throws {
        try syncWrite { db in
            for id in ids { try db.execute(sql: "DELETE FROM caffeineIntake WHERE id = ?", arguments: [id]) }
        }
    }

    /// Replace the health-store intakes from `since` on with `rows`. Older ones and hand-logged ones stay.
    public func replaceImportedCaffeine(since: Int, with rows: [CaffeineRow]) async throws {
        try syncWrite { db in
            try db.execute(sql: "DELETE FROM caffeineIntake WHERE externalId IS NOT NULL AND ts >= ?",
                           arguments: [since])
            for row in rows {
                // A sample older than `since` that is handed back again must not be stored twice.
                try db.execute(sql: "DELETE FROM caffeineIntake WHERE externalId = ?", arguments: [row.externalId])
                try Self.writeCaffeine(db, row)
            }
        }
    }

    // MARK: Hydration entries

    /// One local day's drinks, oldest first.
    public func hydrationRows(day: String) async throws -> [HydrationRow] {
        try syncRead { db in
            try Row.fetchAll(db, sql: """
                SELECT id, day, ts, amountMl FROM hydrationEntry WHERE day = ? ORDER BY ts, id
                """, arguments: [day])
                .map { HydrationRow(id: $0["id"], day: $0["day"], ts: $0["ts"], amountMl: $0["amountMl"]) }
        }
    }

    // Each change writes one drink and the day total in `metricSeries` in ONE transaction, so concurrent
    // taps cannot lose a drink, and a failed read throws before anything is written. The caller names the
    // series that holds the total; each call returns the new total (ml).

    /// Add one drink on top of the banked total, which may count drinks that have no row. A non-positive
    /// amount writes nothing.
    @discardableResult
    public func addHydrationRow(_ row: HydrationRow, totalDeviceId: String, totalKey: String) async throws -> Double {
        try syncWrite { db in
            let banked = try Self.hydrationTotal(db, row.day, totalDeviceId, totalKey)
            guard row.amountMl > 0 else { return banked }
            try Self.writeHydration(db, row)
            let total = banked + Double(row.amountMl)
            _ = try Self.upsertMetricSeries([MetricPoint(day: row.day, key: totalKey, value: total)],
                                            deviceId: totalDeviceId, in: db)
            return total
        }
    }

    /// Set one drink's amount, keeping its time; a non-positive amount deletes it. The day total becomes
    /// the sum of the day's drinks. An id with no row that day writes nothing.
    @discardableResult
    public func setHydrationAmount(id: String, day: String, amountMl: Int,
                                   totalDeviceId: String, totalKey: String) async throws -> Double {
        try syncWrite { db in
            if amountMl > 0 {
                try db.execute(sql: "UPDATE hydrationEntry SET amountMl = ? WHERE id = ? AND day = ?",
                               arguments: [amountMl, id, day])
            } else {
                try db.execute(sql: "DELETE FROM hydrationEntry WHERE id = ? AND day = ?", arguments: [id, day])
            }
            guard db.changesCount > 0 else {
                return try Self.hydrationTotal(db, day, totalDeviceId, totalKey)
            }
            let total = try Double.fetchOne(db, sql: """
                SELECT TOTAL(MAX(amountMl, 0)) FROM hydrationEntry WHERE day = ?
                """, arguments: [day]) ?? 0
            _ = try Self.upsertMetricSeries([MetricPoint(day: day, key: totalKey, value: total)],
                                            deviceId: totalDeviceId, in: db)
            return total
        }
    }

    private static func hydrationTotal(_ db: Database, _ day: String, _ deviceId: String,
                                       _ key: String) throws -> Double {
        try Double.fetchOne(db, sql: "SELECT value FROM metricSeries WHERE deviceId = ? AND day = ? AND key = ?",
                            arguments: [deviceId, day, key]) ?? 0
    }

    static func writeHydration(_ db: Database, _ row: HydrationRow) throws {
        try db.execute(sql: "INSERT OR REPLACE INTO hydrationEntry (id, day, ts, amountMl) VALUES (?, ?, ?, ?)",
                       arguments: [row.id, row.day, row.ts, row.amountMl])
    }

    // MARK: Moments and sleep marks

    /// Every mark of `kind`, oldest first.
    public func marks(_ kind: MarkKind) async throws -> [Int] {
        try syncRead { db in
            try Int.fetchAll(db, sql: "SELECT ts FROM \(kind.rawValue) ORDER BY ts")
        }
    }

    public func addMark(_ kind: MarkKind, ts: Int) async throws {
        try syncWrite { db in
            try db.execute(sql: "INSERT OR IGNORE INTO \(kind.rawValue) (ts) VALUES (?)", arguments: [ts])
        }
    }

    public func clearMarks(_ kind: MarkKind) async throws {
        try syncWrite { db in try db.execute(sql: "DELETE FROM \(kind.rawValue)") }
    }
}
