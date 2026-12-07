import Foundation

/// The fields NOOP reads from one activity-list entry. Names, locations and owner details in the payload are
/// never read.
public struct GarminActivity: Equatable, Sendable {
    public let id: Int64
    public let typeKey: String
    public let startTs: Int
    /// "yyyy-MM-dd HH:mm:ss" in the activity's own zone.
    public let startLocal: String?
    /// Timer time, seconds.
    public let durationS: Double
    /// Wall-clock time including pauses; never less than `durationS`.
    public let elapsedS: Double
    public let distanceM: Double?
    public let avgHr: Int?
    public let maxHr: Int?
    public let calories: Double?
    public let aerobicTE: Double?
    public let anaerobicTE: Double?
    public let vo2max: Double?

    public init(id: Int64, typeKey: String, startTs: Int, startLocal: String?, durationS: Double, elapsedS: Double,
                distanceM: Double?, avgHr: Int?, maxHr: Int?, calories: Double?, aerobicTE: Double?,
                anaerobicTE: Double?, vo2max: Double?) {
        self.id = id
        self.typeKey = typeKey
        self.startTs = startTs
        self.startLocal = startLocal
        self.durationS = durationS
        self.elapsedS = elapsedS
        self.distanceM = distanceM
        self.avgHr = avgHr
        self.maxHr = maxHr
        self.calories = calories
        self.aerobicTE = aerobicTE
        self.anaerobicTE = anaerobicTE
        self.vo2max = vo2max
    }

    public var endTs: Int { startTs + Int(elapsedS.rounded()) }
}

public struct GarminVo2maxDay: Equatable, Sendable {
    public let day: String
    public let running: Double?
    public let cycling: Double?

    public init(day: String, running: Double?, cycling: Double?) {
        self.day = day
        self.running = running
        self.cycling = cycling
    }

    /// The one value for the day: running ("generic") first, else cycling.
    public var value: Double? { running ?? cycling }
}

public enum GarminParser {
    /// `rowCount` is the entries in the page, including any skipped as unusable, so paging stays correct.
    public static func activities(_ data: Data) throws -> (activities: [GarminActivity], rowCount: Int) {
        if data.isEmpty { return ([], 0) }
        guard let rows = try? JSONSerialization.jsonObject(with: data) as? [Any] else {
            throw GarminCloudError.invalidResponse
        }
        return (rows.compactMap { ($0 as? [String: Any]).flatMap(activity) }, rows.count)
    }

    private static func activity(_ r: [String: Any]) -> GarminActivity? {
        func number(_ key: String, _ range: ClosedRange<Double>) -> Double? {
            guard let v = (r[key] as? NSNumber)?.doubleValue, range.contains(v) else { return nil }
            return v
        }
        let week = 7 * 86_400.0
        guard let id = (r["activityId"] as? NSNumber)?.int64Value,
              let duration = number("duration", 1...week),
              let start = (r["startTimeGMT"] as? String).flatMap(gmtSeconds)
                ?? number("beginTimestamp", 1e11...9e15).map({ Int($0 / 1000) }) else { return nil }
        let type = (r["activityType"] as? [String: Any])?["typeKey"] as? String
        return GarminActivity(
            id: id, typeKey: type ?? "other", startTs: start, startLocal: r["startTimeLocal"] as? String,
            durationS: duration, elapsedS: max(duration, number("elapsedDuration", 1...week) ?? duration),
            distanceM: number("distance", 1...10_000_000),
            avgHr: number("averageHR", 25...250).map { Int($0.rounded()) },
            maxHr: number("maxHR", 25...250).map { Int($0.rounded()) },
            calories: number("calories", 1...100_000),
            aerobicTE: number("aerobicTrainingEffect", 0.1...5),
            anaerobicTE: number("anaerobicTrainingEffect", 0.1...5),
            vo2max: number("vO2MaxValue", 10...99))
    }

    /// Garmin's GMT stamps have a space separator and no zone: "2026-01-08 14:10:21".
    static func gmtSeconds(_ s: String) -> Int? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f.date(from: String(s.prefix(19))).map { Int($0.timeIntervalSince1970) }
    }

    /// The max-met daily answer: an array of records (or a single one), each with `generic` (running) and
    /// `cycling` blocks carrying `calendarDate` and the value.
    public static func vo2max(_ data: Data) throws -> [GarminVo2maxDay] {
        if data.isEmpty { return [] }
        guard let json = try? JSONSerialization.jsonObject(with: data) else { throw GarminCloudError.invalidResponse }
        let records: [[String: Any]]
        if let array = json as? [[String: Any]] {
            records = array
        } else if let one = json as? [String: Any] {
            records = [one]
        } else {
            throw GarminCloudError.invalidResponse
        }
        var running: [String: Double] = [:]
        var cycling: [String: Double] = [:]
        for record in records {
            for (key, isRunning) in [("generic", true), ("cycling", false)] {
                guard let block = record[key] as? [String: Any],
                      let day = block["calendarDate"] as? String, day.count == 10,
                      let v = (block["vo2MaxPreciseValue"] as? NSNumber ?? block["vo2MaxValue"] as? NSNumber)?.doubleValue,
                      (10...99).contains(v) else { continue }
                if isRunning { running[day] = v } else { cycling[day] = v }
            }
        }
        return Set(running.keys).union(cycling.keys).sorted()
            .map { GarminVo2maxDay(day: $0, running: running[$0], cycling: cycling[$0]) }
    }
}
