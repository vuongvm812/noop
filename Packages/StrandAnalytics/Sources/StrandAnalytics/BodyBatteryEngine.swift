import Foundation
import WhoopProtocol

// BodyBatteryEngine.swift — a 0–100 intraday energy reserve, computed on-device.
//
// The idea follows the consumer "energy reserve" read (Garmin's Body Battery, built on Firstbeat's
// stress / recovery analysis): the reserve fills during restorative time (sleep, calm and still
// periods) and empties with autonomic stress and cardiac load. This is NOOP's own model over
// signals NOOP already computes; it is not Garmin's or Firstbeat's algorithm, and no constant here
// is taken from either. The rate constants are tuning choices, set so an ordinary day (about 8 h of
// sleep, 16 h awake at stress level 1.5–2) fills about 64 and empties about 45–55 points. They have not
// been validated against a reference device. docs/ANALYTICS.md carries the same table.
//
// Pure and deterministic: no storage, no clock, no locale. Only + − × ÷, min and max touch the
// numbers, so Swift and the Kotlin twin `BodyBatteryEngine` produce identical Doubles.

public enum BodyBatteryEngine {

    // MARK: - Constants

    /// Series resolution: 15 minutes.
    public static let slotSeconds: Int = 900

    /// Start level when both scores exist: Charge carries most of the weight because it already reads
    /// HRV and resting HR; Rest adds how the night itself went.
    public static let chargeWeight: Double = 0.7
    public static let restWeight: Double = 0.3
    /// Start level when there is data for the day but no Charge, no Rest and no earlier end level.
    /// The middle of the scale, so it claims neither a rested nor a depleted morning.
    public static let neutralLevel: Double = 50.0

    /// Points per hour of sleep at quality 1.0 (8 h → 64 points).
    public static let sleepRechargePerHour: Double = 8.0
    /// Sleep quality factor = floor + span × Rest/100 (0.5 at Rest 0, 1.25 at Rest 100). 1.0 without Rest.
    public static let restQualityFloor: Double = 0.5
    public static let restQualitySpan: Double = 0.75
    /// The night's HRV ÷ personal HRV baseline scales sleep recharge, clamped to this range so one
    /// noisy night cannot double or erase the refill. 1.0 without a baseline.
    public static let hrvFactorMin: Double = 0.75
    public static let hrvFactorMax: Double = 1.25

    /// A waking hour below this `DaytimeStress` level (0–3, 1.5 = the day's calm reference) is restful.
    public static let calmStressLevel: Double = 1.0
    /// Share of a slot's motion records that must be below `WorkoutDetector.motionThreshold` to count
    /// as still. Without gravity nothing is still, so no waking recharge is credited.
    public static let stillFraction: Double = 0.90
    /// Points per hour of calm, still waking time at stress level 0; scales to 0 at `calmStressLevel`.
    public static let calmRechargePerHour: Double = 4.0

    /// Points per hour simply for being awake and worn.
    public static let awakeDrainPerHour: Double = 0.5
    /// Points per hour per stress level (level 1.5 → 2.25 /h on top of the awake drain, level 3 → 4.5 /h).
    public static let stressDrainPerLevelHour: Double = 1.5
    /// Points per hour for an activity-masked hour, in place of stress: equal to the drain at the
    /// stress baseline, so moving never costs less than sitting calmly.
    public static let activeDrainPerHour: Double = 2.75
    /// Points per unit of Edwards TRIMP (zone weight × minutes, `StrainScorer`'s zones): one hour in
    /// zone 3 is TRIMP 180 → 21.6 points.
    public static let drainPerTrimp: Double = 0.12

    /// Sleep spans no further apart than this (2 h) belong to one night, so a night split by a long
    /// waking does not move the morning to the first half.
    public static let nightGapSeconds: Int = 7_200
    /// A night ending before this offset from local midnight (15:00) is preferred as the day's night, so
    /// an afternoon nap longer than a short night does not become the morning.
    public static let morningCutoffSeconds: Int = 54_000

    // MARK: - Input / output

    /// One sleep span, unix seconds.
    public struct SleepSpan: Equatable, Sendable {
        public let start: Int
        public let end: Int
        public init(start: Int, end: Int) {
            self.start = start
            self.end = end
        }
    }

    public struct Inputs: Sendable {
        /// Local midnight of the day, unix seconds.
        public let dayStartTs: Int
        /// End of the window to model: the next local midnight, or now for the day in progress.
        public let endTs: Int
        /// The day's Charge (recovery, 0–100).
        public let charge: Double?
        /// Last night's Rest (`sleep_performance`, 0–100).
        public let rest: Double?
        /// The previous day's end level.
        public let previousEnd: Double?
        /// Last night's HRV ÷ the personal HRV baseline.
        public let hrvRatio: Double?
        /// Sleep spans touching the day (naps included).
        public let sleeps: [SleepSpan]
        /// `DaytimeStress.analyze(...).hours` for the day.
        public var stressHours: [DaytimeStress.HourPoint]
        public let hr: [HRSample]
        public let gravity: [GravitySample]
        public let restingHR: Double
        public let maxHR: Double

        public init(dayStartTs: Int, endTs: Int, charge: Double? = nil, rest: Double? = nil,
                    previousEnd: Double? = nil, hrvRatio: Double? = nil, sleeps: [SleepSpan] = [],
                    stressHours: [DaytimeStress.HourPoint] = [], hr: [HRSample] = [],
                    gravity: [GravitySample] = [], restingHR: Double = StrainScorer.defaultRestingHR,
                    maxHR: Double = Double(StrainScorer.defaultMaxHR())) {
            self.dayStartTs = dayStartTs
            self.endTs = endTs
            self.charge = charge
            self.rest = rest
            self.previousEnd = previousEnd
            self.hrvRatio = hrvRatio
            self.sleeps = sleeps
            self.stressHours = stressHours
            self.hr = hr
            self.gravity = gravity
            self.restingHR = restingHR
            self.maxHR = maxHR
        }
    }

    /// Where the start level came from.
    public enum StartSource: String, Sendable {
        case chargeAndRest, charge, rest, carried, neutral
    }

    /// The level at the END of one slot.
    public struct Point: Equatable, Sendable {
        public let ts: Int
        public let level: Double
        public init(ts: Int, level: Double) {
            self.ts = ts
            self.level = level
        }
    }

    public struct Result: Equatable, Sendable {
        public let points: [Point]
        /// The morning level: at wake when a score set it, else at midnight.
        public let startLevel: Double
        public let startSource: StartSource
        /// The level at `endTs`.
        public let endLevel: Double
        /// Sum of every rise across the series.
        public let charged: Double
        /// Sum of every fall across the series, as a positive number.
        public let drained: Double
        /// What the night put back, capped at the morning level and never negative: the morning level
        /// minus the previous day's end, plus the modelled recharge of the night's sleep before
        /// midnight (the previous end already holds it); without a previous end, the modelled recharge
        /// of the whole night. nil without a night sleep and a score.
        public let overnightRecharge: Double?
    }

    // MARK: - Compute

    /// The morning level and its source. Kotlin twin: `BodyBatteryEngine.startLevel`.
    public static func startLevel(charge: Double?, rest: Double?,
                                  previousEnd: Double?) -> (level: Double, source: StartSource) {
        if let c = charge, let r = rest { return (clamp(chargeWeight * c + restWeight * r), .chargeAndRest) }
        if let c = charge { return (clamp(c), .charge) }
        if let r = rest { return (clamp(r), .rest) }
        if let p = previousEnd { return (clamp(p), .carried) }
        return (neutralLevel, .neutral)
    }

    /// Sleep recharge multiplier from Rest and HRV-vs-baseline. Kotlin twin: `BodyBatteryEngine.qualityFactor`.
    public static func qualityFactor(rest: Double?, hrvRatio: Double?) -> Double {
        let fromRest = rest.map { restQualityFloor + restQualitySpan * (clamp($0) / 100.0) } ?? 1.0
        let fromHrv = hrvRatio.map { min(max($0, hrvFactorMin), hrvFactorMax) } ?? 1.0
        return fromRest * fromHrv
    }

    /// `compute` with the day's stress hours scored from its own streams (day-relative `DaytimeStress`),
    /// the composition the app runs. Kotlin twin: `BodyBatteryEngine.computeFromStreams`.
    public static func computeFromStreams(_ input: Inputs, rr: [RRInterval],
                                          tzOffsetSeconds: Int) -> Result? {
        var scored = input
        scored.stressHours = DaytimeStress.analyze(hr: input.hr, rr: rr, gravity: input.gravity,
                                                   tzOffsetSeconds: tzOffsetSeconds).hours
        return compute(scored)
    }

    /// The day's series, or nil when there is nothing at all to model (no HR, sleep or score).
    ///
    /// Each slot's change is computed independently of the level. When a score sets the morning level
    /// it is pinned at wake: later slots integrate forward and earlier ones backward, so the night
    /// reads as a refill that arrives at the morning level. With a previous end level the pre-wake path
    /// is then offset to start from it at midnight, the offset fading to zero at wake. Without a score
    /// the carried or neutral level is pinned at midnight and everything integrates forward.
    /// Kotlin twin: `BodyBatteryEngine.compute`.
    public static func compute(_ input: Inputs) -> Result? {
        let span = input.endTs - input.dayStartTs
        guard span > 0 else { return nil }
        let sleeps = mergedSleeps(input.sleeps)
        let hr = input.hr.filter { $0.ts >= input.dayStartTs && $0.ts < input.endTs }
            .sorted { $0.ts < $1.ts }
        let slotCount = (span + slotSeconds - 1) / slotSeconds
        let daySleeps = sleeps.filter { $0.end > input.dayStartTs && $0.start < input.endTs }
        if hr.isEmpty && daySleeps.isEmpty && input.charge == nil && input.rest == nil { return nil }

        // Cardiac load per slot, awake samples only.
        var trimp = [Double](repeating: 0.0, count: slotCount)
        var worn = [Bool](repeating: false, count: slotCount)
        let reserve = input.maxHR - input.restingHR
        let durations = StrainScorer.sampleDurationsMinutes(hr)
        var sleepIndex = 0
        for i in hr.indices {
            let ts = hr[i].ts
            let slot = (ts - input.dayStartTs) / slotSeconds
            worn[slot] = true
            while sleepIndex < daySleeps.count && daySleeps[sleepIndex].end <= ts { sleepIndex += 1 }
            let asleep = sleepIndex < daySleeps.count && daySleeps[sleepIndex].start <= ts
            if !asleep && reserve > 0 {
                trimp[slot] += Double(StrainScorer.zoneWeight(Double(hr[i].bpm), restingHR: input.restingHR,
                                                              hrReserve: reserve)) * durations[i]
            }
        }

        // Stillness per slot.
        var motionRecords = [Int](repeating: 0, count: slotCount)
        var stillRecords = [Int](repeating: 0, count: slotCount)
        for p in WorkoutDetector.activitySeries(input.gravity)
        where p.ts >= input.dayStartTs && p.ts < input.endTs {
            let slot = (p.ts - input.dayStartTs) / slotSeconds
            motionRecords[slot] += 1
            if p.intensity <= WorkoutDetector.motionThreshold { stillRecords[slot] += 1 }
        }

        let quality = qualityFactor(rest: input.rest, hrvRatio: input.hrvRatio)
        let hours = input.stressHours.sorted { $0.startTs < $1.startTs }
        var hourIndex = 0
        var deltas = [Double](repeating: 0.0, count: slotCount)
        for slot in 0..<slotCount {
            let from = input.dayStartTs + slot * slotSeconds
            let to = min(from + slotSeconds, input.endTs)
            let seconds = to - from
            var asleepSeconds = 0
            for s in daySleeps { asleepSeconds += max(0, min(s.end, to) - max(s.start, from)) }
            var delta = sleepRechargePerHour * quality * (Double(asleepSeconds) / 3600.0)
            let awakeHours = Double(seconds - asleepSeconds) / 3600.0
            while hourIndex < hours.count && hours[hourIndex].startTs + DaytimeStress.bucketSeconds <= from {
                hourIndex += 1
            }
            let hour = hourIndex < hours.count && hours[hourIndex].startTs <= from ? hours[hourIndex] : nil
            if awakeHours > 0 && worn[slot] {
                let still = motionRecords[slot] > 0
                    && Double(stillRecords[slot]) / Double(motionRecords[slot]) >= stillFraction
                let level = hour?.level
                if hour?.maskedForActivity == true {
                    delta -= activeDrainPerHour * awakeHours
                } else if let l = level, l < calmStressLevel, still, trimp[slot] == 0 {
                    delta += calmRechargePerHour * ((calmStressLevel - l) / calmStressLevel) * awakeHours
                } else {
                    delta -= (awakeDrainPerHour + stressDrainPerLevelHour * (level ?? 0)) * awakeHours
                }
                delta -= drainPerTrimp * trimp[slot]
            }
            deltas[slot] = delta
        }

        let night = mainNight(sleeps, dayStartTs: input.dayStartTs, endTs: input.endTs)

        let start = startLevel(charge: input.charge, rest: input.rest, previousEnd: input.previousEnd)
        let scored = start.source == .chargeAndRest || start.source == .charge || start.source == .rest
        var anchor = 0
        if scored {
            // Without a night sleep the morning is the start of the waking window.
            let wake = night?.end ?? input.dayStartTs + DaytimeStress.wakingStartHour * 3600
            anchor = min(max((wake - input.dayStartTs + slotSeconds / 2) / slotSeconds, 0), slotCount)
        }

        // levels[i] is the level at the start of slot i; levels[slotCount] at endTs.
        var levels = [Double](repeating: 0.0, count: slotCount + 1)
        levels[anchor] = start.level
        for i in anchor..<slotCount { levels[i + 1] = clamp(levels[i] + deltas[i]) }
        for i in stride(from: anchor - 1, through: 0, by: -1) { levels[i] = clamp(levels[i + 1] - deltas[i]) }
        // Continue from yesterday: shift the pre-wake path onto its end level, fading out toward wake.
        if scored, let p = input.previousEnd, anchor > 0 {
            let offset = clamp(p) - levels[0]
            for i in 0..<anchor {
                levels[i] = clamp(levels[i] + offset * (Double(anchor - i) / Double(anchor)))
            }
        }

        var charged = 0.0
        var drained = 0.0
        var points: [Point] = []
        points.reserveCapacity(slotCount)
        for i in 0..<slotCount {
            let change = levels[i + 1] - levels[i]
            if change > 0 { charged += change } else { drained -= change }
            points.append(Point(ts: min(input.dayStartTs + (i + 1) * slotSeconds, input.endTs),
                                level: levels[i + 1]))
        }

        var overnight: Double?
        if scored, let n = night {
            if let p = input.previousEnd {
                let beforeMidnight = sleepRechargePerHour * quality * (Double(n.secondsBeforeDay) / 3600.0)
                overnight = min(start.level, max(0.0, start.level - clamp(p) + beforeMidnight))
            } else {
                overnight = min(start.level, sleepRechargePerHour * quality * (Double(n.asleepSeconds) / 3600.0))
            }
        }

        return Result(points: points, startLevel: start.level, startSource: start.source,
                      endLevel: levels[slotCount], charged: charged, drained: drained,
                      overnightRecharge: overnight)
    }

    // MARK: - Helpers

    /// One night: spans chained across gaps of at most `nightGapSeconds`.
    struct Night: Equatable {
        var end: Int
        /// Sum of the spans' durations; the gaps between them are not sleep.
        var asleepSeconds: Int
        /// The part of `asleepSeconds` before the day's local midnight.
        var secondsBeforeDay: Int
    }

    /// The day's night, used for the wake anchor and the overnight recharge only: of the nights ending
    /// inside the window, the one with the most sleep among those ending before `morningCutoffSeconds`,
    /// else the one with the most sleep overall. `sleeps` must already be merged.
    /// Kotlin twin: `BodyBatteryEngine.mainNight`.
    static func mainNight(_ sleeps: [SleepSpan], dayStartTs: Int, endTs: Int) -> Night? {
        var nights: [Night] = []
        for s in sleeps where s.start < endTs {
            let seconds = s.end - s.start
            let before = max(0, min(s.end, dayStartTs) - s.start)
            if let last = nights.last, s.start - last.end <= nightGapSeconds {
                nights[nights.count - 1] = Night(end: s.end, asleepSeconds: last.asleepSeconds + seconds,
                                                 secondsBeforeDay: last.secondsBeforeDay + before)
            } else {
                nights.append(Night(end: s.end, asleepSeconds: seconds, secondsBeforeDay: before))
            }
        }
        let ending = nights.filter { $0.end > dayStartTs && $0.end <= endTs }
        let morning = ending.filter { $0.end < dayStartTs + morningCutoffSeconds }
        var best: Night?
        for n in morning.isEmpty ? ending : morning {
            if let b = best, b.asleepSeconds >= n.asleepSeconds { continue }
            best = n
        }
        return best
    }

    /// Kotlin twin: `BodyBatteryEngine.clamp`.
    static func clamp(_ v: Double) -> Double { min(max(v, 0.0), 100.0) }

    /// Sleep spans sorted and merged, so overlapping rows from two sources count once.
    /// Kotlin twin: `BodyBatteryEngine.mergedSleeps`.
    static func mergedSleeps(_ sleeps: [SleepSpan]) -> [SleepSpan] {
        var out: [SleepSpan] = []
        for s in sleeps.filter({ $0.end > $0.start }).sorted(by: { ($0.start, $0.end) < ($1.start, $1.end) }) {
            if let last = out.last, s.start <= last.end {
                out[out.count - 1] = SleepSpan(start: last.start, end: max(last.end, s.end))
            } else {
                out.append(s)
            }
        }
        return out
    }
}
