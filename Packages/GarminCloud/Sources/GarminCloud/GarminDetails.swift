import Foundation

/// The totals `activity-service/activity/{id}` adds to the activity list's entry.
public struct GarminActivitySummary: Equatable, Sendable {
    public var distanceM: Double?
    public var durationS: Double?
    public var avgHr: Int?
    public var maxHr: Int?
    public var calories: Double?
    public var avgSpeedMps: Double?
    /// Steps per minute on foot, revolutions or strokes per minute otherwise.
    public var avgCadence: Double?
    public var avgPowerW: Double?
    public var ascentM: Double?
    public var descentM: Double?
    public var aerobicTE: Double?
    public var anaerobicTE: Double?

    public init(distanceM: Double? = nil, durationS: Double? = nil, avgHr: Int? = nil, maxHr: Int? = nil,
                calories: Double? = nil, avgSpeedMps: Double? = nil, avgCadence: Double? = nil,
                avgPowerW: Double? = nil, ascentM: Double? = nil, descentM: Double? = nil,
                aerobicTE: Double? = nil, anaerobicTE: Double? = nil) {
        self.distanceM = distanceM
        self.durationS = durationS
        self.avgHr = avgHr
        self.maxHr = maxHr
        self.calories = calories
        self.avgSpeedMps = avgSpeedMps
        self.avgCadence = avgCadence
        self.avgPowerW = avgPowerW
        self.ascentM = ascentM
        self.descentM = descentM
        self.aerobicTE = aerobicTE
        self.anaerobicTE = anaerobicTE
    }
}

/// One instant of an activity's time series. A metric the activity did not record is nil.
public struct GarminActivityPoint: Equatable, Sendable {
    /// Epoch seconds.
    public var ts: Int
    public var hr: Int?
    public var speedMps: Double?
    public var cadence: Double?
    public var elevationM: Double?
    public var powerW: Double?

    public init(ts: Int, hr: Int? = nil, speedMps: Double? = nil, cadence: Double? = nil,
                elevationM: Double? = nil, powerW: Double? = nil) {
        self.ts = ts
        self.hr = hr
        self.speedMps = speedMps
        self.cadence = cadence
        self.elevationM = elevationM
        self.powerW = powerW
    }
}

/// One position of an activity's GPS track.
public struct GarminTrackPoint: Equatable, Sendable {
    public var lat: Double
    public var lon: Double
    public var elevationM: Double?
    /// Epoch milliseconds.
    public var tMs: Int64?

    public init(lat: Double, lon: Double, elevationM: Double? = nil, tMs: Int64? = nil) {
        self.lat = lat
        self.lon = lon
        self.elevationM = elevationM
        self.tMs = tMs
    }
}

/// One lap, as Garmin recorded it.
public struct GarminLap: Equatable, Codable, Sendable {
    /// Epoch seconds.
    public var startTs: Int
    public var durationS: Double
    public var distanceM: Double?
    public var avgHr: Int?
    public var maxHr: Int?
    public var avgCadence: Double?
    public var avgPowerW: Double?
    public var ascentM: Double?
    public var descentM: Double?

    public init(startTs: Int, durationS: Double, distanceM: Double? = nil, avgHr: Int? = nil, maxHr: Int? = nil,
                avgCadence: Double? = nil, avgPowerW: Double? = nil, ascentM: Double? = nil,
                descentM: Double? = nil) {
        self.startTs = startTs
        self.durationS = durationS
        self.distanceM = distanceM
        self.avgHr = avgHr
        self.maxHr = maxHr
        self.avgCadence = avgCadence
        self.avgPowerW = avgPowerW
        self.ascentM = ascentM
        self.descentM = descentM
    }
}

/// Everything the three detail endpoints give for one activity. An indoor activity has an empty `track`.
public struct GarminActivityDetail: Equatable, Sendable {
    public var summary: GarminActivitySummary
    public var series: [GarminActivityPoint]
    public var track: [GarminTrackPoint]
    public var laps: [GarminLap]

    public init(summary: GarminActivitySummary = GarminActivitySummary(), series: [GarminActivityPoint] = [],
                track: [GarminTrackPoint] = [], laps: [GarminLap] = []) {
        self.summary = summary
        self.series = series
        self.track = track
        self.laps = laps
    }
}

extension GarminParser {
    /// `activity-service/activity/{id}`: the numbers under `summaryDTO`.
    public static func summary(_ data: Data) throws -> GarminActivitySummary {
        guard let root = try object(data), let s = root["summaryDTO"] as? [String: Any] else {
            return GarminActivitySummary()
        }
        return GarminActivitySummary(
            distanceM: number(s["distance"], 1...10_000_000),
            durationS: number(s["duration"], 1...week),
            avgHr: heartRate(s["averageHR"]), maxHr: heartRate(s["maxHR"]),
            calories: number(s["calories"], 1...100_000),
            avgSpeedMps: speed(s["averageSpeed"]),
            avgCadence: cadence(s),
            avgPowerW: number(s["averagePower"], powers),
            ascentM: number(s["elevationGain"], climbs), descentM: number(s["elevationLoss"], climbs),
            aerobicTE: number(s["trainingEffect"] ?? s["aerobicTrainingEffect"], 0.1...5),
            anaerobicTE: number(s["anaerobicTrainingEffect"], 0.1...5))
    }

    /// `activity-service/activity/{id}/splits`: the laps under `lapDTOs`, in start order.
    public static func laps(_ data: Data) throws -> [GarminLap] {
        guard let root = try object(data) else { return [] }
        return (root["lapDTOs"] as? [Any] ?? []).compactMap { entry -> GarminLap? in
            guard let lap = entry as? [String: Any],
                  let start = (lap["startTimeGMT"] as? String).flatMap(isoSeconds),
                  let duration = number(lap["duration"], 0.1...week) else { return nil }
            return GarminLap(
                startTs: start, durationS: duration,
                distanceM: number(lap["distance"], 1...10_000_000),
                avgHr: heartRate(lap["averageHR"]), maxHr: heartRate(lap["maxHR"]),
                avgCadence: cadence(lap), avgPowerW: number(lap["averagePower"], powers),
                ascentM: number(lap["elevationGain"], climbs), descentM: number(lap["elevationLoss"], climbs))
        }.sorted { $0.startTs < $1.startTs }
    }

    /// `activity-service/activity/{id}/details`: `metricDescriptors` names the columns of each
    /// `activityDetailMetrics` row, and `geoPolylineDTO` holds the GPS track.
    public static func details(_ data: Data) throws -> (series: [GarminActivityPoint], track: [GarminTrackPoint]) {
        guard let root = try object(data) else { return ([], []) }
        var column: [String: Int] = [:]
        for entry in root["metricDescriptors"] as? [Any] ?? [] {
            guard let d = entry as? [String: Any], let key = d["key"] as? String,
                  let index = (d["metricsIndex"] as? NSNumber)?.intValue else { continue }
            column[key] = index
        }
        var series: [GarminActivityPoint] = []
        var positions: [GarminTrackPoint] = []
        for entry in root["activityDetailMetrics"] as? [Any] ?? [] {
            guard let metrics = (entry as? [String: Any])?["metrics"] as? [Any] else { continue }
            func value(_ key: String) -> Any? {
                guard let i = column[key], metrics.indices.contains(i) else { return nil }
                return metrics[i]
            }
            guard let tMs = number(value("directTimestamp"), timestampsMs) else { continue }
            let elevation = number(value("directElevation"), elevations)
            // Running cadence comes per leg and as total steps; only the total is steps per minute.
            let cadence = number(value("directDoubleCadence"), cadences)
                ?? number(value("directRunCadence"), cadences).map { $0 * 2 }
                ?? number(value("directBikeCadence"), cadences)
                ?? number(value("directSwimCadence"), cadences)
            series.append(GarminActivityPoint(
                ts: Int((tMs / 1000).rounded(.down)), hr: heartRate(value("directHeartRate")),
                speedMps: speed(value("directSpeed")), cadence: cadence, elevationM: elevation,
                powerW: number(value("directPower"), powers)))
            if let p = position(value("directLatitude"), value("directLongitude")) {
                positions.append(GarminTrackPoint(lat: p.lat, lon: p.lon, elevationM: elevation, tMs: Int64(tMs)))
            }
        }
        series.sort { $0.ts < $1.ts }
        let elevationAt = Dictionary(series.compactMap { p in p.elevationM.map { (p.ts, $0) } },
                                     uniquingKeysWith: { a, _ in a })
        let polyline = (root["geoPolylineDTO"] as? [String: Any])?["polyline"] as? [Any] ?? []
        let track = polyline.compactMap { entry -> GarminTrackPoint? in
            guard let p = entry as? [String: Any], (p["valid"] as? NSNumber)?.boolValue != false,
                  let at = position(p["lat"], p["lon"]) else { return nil }
            let tMs = number(p["time"], timestampsMs)
            return GarminTrackPoint(
                lat: at.lat, lon: at.lon,
                elevationM: number(p["altitude"], elevations) ?? tMs.flatMap { elevationAt[Int($0 / 1000)] },
                tMs: tMs.map { Int64($0) })
        }
        return (series, track.isEmpty ? positions : track)
    }

    private static let week = 7 * 86_400.0
    private static let speeds = 0.0...150
    private static let cadences = 1.0...300
    private static let powers = 0.0...3_000
    private static let climbs = 0.0...100_000
    private static let elevations = -500.0...9_000
    private static let timestampsMs = 1e11...9e12

    private static func object(_ data: Data) throws -> [String: Any]? {
        if data.isEmpty { return nil }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw GarminCloudError.invalidResponse
        }
        return json
    }

    private static func number(_ any: Any?, _ range: ClosedRange<Double>) -> Double? {
        guard let v = (any as? NSNumber)?.doubleValue, range.contains(v) else { return nil }
        return v
    }

    /// A crawl below 0.1 m/s is standing still: a pace computed from it would overflow an Int.
    private static func speed(_ any: Any?) -> Double? {
        number(any, speeds).map { $0 < 0.1 ? 0 : $0 }
    }

    private static func heartRate(_ any: Any?) -> Int? {
        number(any, 25...250).map { Int($0.rounded()) }
    }

    private static func cadence(_ r: [String: Any]) -> Double? {
        number(r["averageRunCadence"], cadences) ?? number(r["averageBikeCadence"], cadences)
            ?? number(r["averageBikingCadenceInRevPerMinute"], cadences)
            ?? number(r["averageSwimCadence"], cadences)
    }

    /// A fix at (0, 0) is a receiver with no position yet.
    private static func position(_ lat: Any?, _ lon: Any?) -> (lat: Double, lon: Double)? {
        guard let lat = number(lat, -90...90), let lon = number(lon, -180...180), lat != 0 || lon != 0 else {
            return nil
        }
        return (lat, lon)
    }

    /// The detail endpoints' GMT stamps use a "T" separator ("2026-01-08T14:10:21.0").
    private static func isoSeconds(_ s: String) -> Int? {
        gmtSeconds(s.replacingOccurrences(of: "T", with: " "))
    }
}
