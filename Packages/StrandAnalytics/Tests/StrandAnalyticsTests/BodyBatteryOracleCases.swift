import Foundation
import StrandAnalytics
import WhoopProtocol

/// Synthetic days shared by the Body Battery tests and the cross-platform oracle.
/// The Kotlin `BodyBatteryEngineTest` builds the same days.
enum BodyBatteryOracleCases {

    static let dayStart = 1_699_999_200

    static func at(_ minutes: Int) -> Int { dayStart + minutes * 60 }

    /// A day with one HR and one gravity record a minute. Sleep 00:00–07:00, awake 07:00–23:00.
    static func day(name: String, charge: Double?, rest: Double?, previousEnd: Double? = nil,
                    hrvRatio: Double? = nil, stress: Double, workout: Bool = false,
                    endMinute: Int = 1440,
                    sleeps: [(Int, Int)] = [(-60, 420), (1380, 1500)]) -> (String, BodyBatteryEngine.Inputs) {
        var hr: [HRSample] = []
        var gravity: [GravitySample] = []
        for m in 0..<endMinute {
            let training = workout && m >= 1020 && m < 1080
            let bpm = m < 420 ? 52 : (training ? 165 : 68 + m % 7)
            hr.append(HRSample(ts: at(m), bpm: bpm))
            let swing = training && m % 2 == 0
            gravity.append(GravitySample(ts: at(m), x: swing ? 1.0 : 0.0, y: 0.0, z: swing ? 0.0 : 1.0))
        }
        var hours: [DaytimeStress.HourPoint] = []
        for h in 0..<(endMinute / 60) {
            let masked = workout && h == 17
            hours.append(DaytimeStress.HourPoint(hour: h, startTs: at(h * 60), level: masked ? nil : stress,
                                                 meanHR: 70, rmssd: nil, maskedForActivity: masked,
                                                 asleep: h < 6 || h >= 22))
        }
        return (name, BodyBatteryEngine.Inputs(
            dayStartTs: dayStart, endTs: at(endMinute), charge: charge, rest: rest,
            previousEnd: previousEnd, hrvRatio: hrvRatio,
            sleeps: sleeps.map { BodyBatteryEngine.SleepSpan(start: at($0.0), end: at($0.1)) },
            stressHours: hours, hr: hr, gravity: gravity, restingHR: 52, maxHR: 188))
    }

    static var all: [(String, BodyBatteryEngine.Inputs)] {
        [
            day(name: "restful", charge: 82, rest: 88, previousEnd: 30, hrvRatio: 1.1, stress: 0.4),
            day(name: "stressful", charge: 55, rest: 60, previousEnd: 30, hrvRatio: 0.9, stress: 2.6),
            day(name: "workout", charge: 70, rest: 75, stress: 1.5, workout: true),
            day(name: "chargeOnly", charge: 64, rest: nil, stress: 1.5),
            day(name: "restOnly", charge: nil, rest: 71, stress: 1.5),
            day(name: "carried", charge: nil, rest: nil, previousEnd: 22, stress: 1.5),
            day(name: "coldStart", charge: nil, rest: nil, stress: 1.5),
            day(name: "partial", charge: 70, rest: 75, hrvRatio: 3.0, stress: 1.2, endMinute: 607),
            day(name: "splitNight", charge: 70, rest: 75, previousEnd: 40, stress: 1.5,
                sleeps: [(-90, 180), (270, 420)]),
            day(name: "longNap", charge: 60, rest: 55, stress: 1.5, sleeps: [(120, 360), (780, 1080)]),
            day(name: "noNight", charge: 60, rest: 55, previousEnd: 40, stress: 1.5, sleeps: []),
            day(name: "overlap", charge: 70, rest: 75, stress: 1.5, sleeps: [(0, 300), (240, 420), (60, 120)]),
            ("scoreOnly", BodyBatteryEngine.Inputs(dayStartTs: dayStart, endTs: at(1440), charge: 66)),
            ("empty", BodyBatteryEngine.Inputs(dayStartTs: dayStart, endTs: at(1440))),
        ]
    }

    static func dump() -> String {
        var lines: [String] = []
        func f(_ v: Double) -> String { String(format: "%.9f", v) }
        for (name, input) in all {
            guard let r = BodyBatteryEngine.compute(input) else {
                lines.append("\(name) nil")
                continue
            }
            lines.append("\(name) \(r.startSource.rawValue) start=\(f(r.startLevel)) end=\(f(r.endLevel)) "
                         + "charged=\(f(r.charged)) drained=\(f(r.drained)) "
                         + "overnight=\(r.overnightRecharge.map(f) ?? "nil") n=\(r.points.count)")
            var hourly: [String] = []
            for i in stride(from: 3, to: r.points.count, by: 4) { hourly.append(f(r.points[i].level)) }
            lines.append("\(name) levels \(hourly.joined(separator: ","))")
        }
        return lines.joined(separator: "\n")
    }
}
