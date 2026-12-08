import Foundation

// MARK: - Pulse arrival time
//
// The delay from an ECG R peak to the foot of the pulse in the optical (PPG) windows banked over the same
// seconds. Both clocks are the strap's own. The optical sample rate is measured from the window clock and
// checked against the ECG heart rate, never assumed. Only + - * / and sqrt on Double in a fixed order, so
// this file and its Kotlin twin (`com.noop.analytics.EcgPulseArrival`) produce identical output.
// `Tools/ecg_ptt_validate.py` compiles this file on its own, so keep it dependency-free.
//
// A relative vascular-timing figure. It is not a blood pressure and cannot be turned into one here.

/// One banked optical window: its first sample's time and its reconstructed samples.
public struct EcgOpticalWindow: Equatable, Sendable {
    /// Wall-clock seconds, including the window's sub-second.
    public let time: Double
    public let values: [Double]
    /// Acquisition burst counter; samples of different bursts are not contiguous.
    public let burst: Int?

    public init(time: Double, values: [Double], burst: Int?) {
        self.time = time
        self.values = values
        self.burst = burst
    }
}

public enum EcgPulseArrivalStatus: String, Equatable, Sendable {
    case measured
    /// No optical window overlaps the capture.
    case noOptical = "no_optical"
    /// Windows were banked without their sub-second, so they cannot be placed against the ECG.
    case noSubsecond = "no_subsecond"
    /// Too few consecutive windows to measure the optical rate.
    case tooFewWindows = "too_few_windows"
    case irregularTiming = "irregular_timing"
    /// The pulse rate in the optical signal disagrees with the ECG heart rate.
    case rateDisagrees = "rate_disagrees"
    /// Too few beats with a clear pulse foot.
    case tooFewBeats = "too_few_beats"
    /// The per-beat delays scatter too widely to mean one thing.
    case inconsistent
}

public struct EcgPulseArrivalResult: Equatable, Sendable {
    public let status: EcgPulseArrivalStatus
    /// Nil unless the optical clock could be measured.
    public let opticalRateHz: Double?
    /// Nil unless `status` is `.measured`.
    public let meanMs: Double?
    public let sdMs: Double?
    public let beatsUsed: Int
    /// R peaks with optical signal around them.
    public let beatsEligible: Int

    public init(status: EcgPulseArrivalStatus, opticalRateHz: Double?, meanMs: Double?, sdMs: Double?,
                beatsUsed: Int, beatsEligible: Int) {
        self.status = status
        self.opticalRateHz = opticalRateHz
        self.meanMs = meanMs
        self.sdMs = sdMs
        self.beatsUsed = beatsUsed
        self.beatsEligible = beatsEligible
    }
}

public enum EcgPulseArrival {
    public static let minDelaySeconds = 0.10
    public static let maxDelaySeconds = 0.45
    public static let minBeats = 20
    public static let maxSdMs = 60.0
    /// Mean distance allowed between a window's clock and the clock the measured rate predicts.
    public static let maxResidualSeconds = 0.020
    private static let minRateHz = 15.0
    private static let hrTolerance = 0.10
    private static let gridStep = 0.002

    /// One stretch of contiguous optical samples: sample i is at `start + i / rate`.
    struct Run {
        let start: Double
        let values: [Double]
    }

    /// Kotlin twin: `EcgPulseArrival.refused`.
    private static func refused(_ status: EcgPulseArrivalStatus, rate: Double? = nil, used: Int = 0,
                                eligible: Int = 0) -> EcgPulseArrivalResult {
        EcgPulseArrivalResult(status: status, opticalRateHz: rate, meanMs: nil, sdMs: nil,
                              beatsUsed: used, beatsEligible: eligible)
    }

    /// `rTimes` are the R peaks' wall-clock seconds, ascending; `rrMs` the ECG intervals between them.
    /// Kotlin twin: `EcgPulseArrival.analyze`.
    public static func analyze(rTimes: [Double], rrMs: [Double],
                               windows: [EcgOpticalWindow]) -> EcgPulseArrivalResult {
        if windows.isEmpty { return refused(.noOptical) }
        let grouped = group(windows)
        var samples = 0.0
        var seconds = 0.0
        var intervals = 0
        for run in grouped where run.count >= 2 {
            for i in 0..<(run.count - 1) { samples += Double(run[i].values.count) }
            seconds += run[run.count - 1].time - run[0].time
            intervals += run.count - 1
        }
        if intervals < 10 || seconds <= 0 { return refused(.tooFewWindows) }
        let rate = samples / seconds
        if rate < minRateHz { return refused(.irregularTiming) }

        var runs = [Run]()
        var residual = 0.0
        var points = 0
        for run in grouped where run.count >= 2 {
            var before = 0.0
            var offsets = [Double]()
            var values = [Double]()
            for window in run {
                offsets.append(window.time - run[0].time - before / rate)
                before += Double(window.values.count)
                values.append(contentsOf: window.values)
            }
            var sum = 0.0
            for o in offsets { sum += o }
            let mean = sum / Double(offsets.count)
            for o in offsets { residual += abs(o - mean) }
            points += offsets.count
            runs.append(Run(start: run[0].time + mean, values: values))
        }
        if residual / Double(points) > maxResidualSeconds { return refused(.irregularTiming) }

        // The systolic upstroke is the steeper limb, so it decides which way up the signal is.
        var skew = 0.0
        for run in runs {
            for i in 1..<run.values.count {
                let d = run.values[i] - run.values[i - 1]
                skew += d * d * d
            }
        }
        if skew < 0 { runs = runs.map { Run(start: $0.start, values: $0.values.map { -$0 }) } }

        let beatSeconds = rrMs.filter { $0 >= 270 && $0 <= 2000 }.sorted()
        if beatSeconds.isEmpty { return refused(.tooFewBeats, rate: rate) }
        let ecgInterval = median(beatSeconds) / 1000.0
        guard let pulseInterval = pulseInterval(runs, rate: rate, expected: ecgInterval) else {
            return refused(.tooFewBeats, rate: rate)
        }
        if abs(pulseInterval - ecgInterval) / ecgInterval > hrTolerance { return refused(.rateDisagrees, rate: rate) }

        var delays = [Double]()
        var heights = [Double]()
        var eligible = 0
        var k = 0
        for r in rTimes {
            while k < runs.count && end(runs[k], rate: rate) < r + 0.80 { k += 1 }
            if k >= runs.count { break }
            let run = runs[k]
            if r < run.start { continue }
            eligible += 1
            guard let found = foot(run, rate: rate, r: r) else { continue }
            if found.delay < minDelaySeconds || found.delay > maxDelaySeconds { continue }
            delays.append(found.delay)
            heights.append(found.height)
        }
        if delays.isEmpty { return refused(.tooFewBeats, rate: rate, eligible: eligible) }

        // Weak or outsized pulses, then delays far from the rest.
        let typical = median(heights.sorted())
        var clear = [Double]()
        for (i, delay) in delays.enumerated() where heights[i] >= 0.3 * typical && heights[i] <= 3.0 * typical {
            clear.append(delay)
        }
        if clear.isEmpty { return refused(.tooFewBeats, rate: rate, eligible: eligible) }
        let centre = median(clear.sorted())
        let spread = median(clear.map { abs($0 - centre) }.sorted())
        let limit = max(0.050, 3.0 * 1.4826 * spread)
        let kept = clear.filter { abs($0 - centre) <= limit }
        if kept.count < minBeats || kept.count * 2 < eligible {
            return refused(.tooFewBeats, rate: rate, used: kept.count, eligible: eligible)
        }
        var sum = 0.0
        for v in kept { sum += v }
        let mean = sum / Double(kept.count)
        var squares = 0.0
        for v in kept { squares += (v - mean) * (v - mean) }
        let sd = (squares / Double(kept.count - 1)).squareRoot()
        if sd * 1000.0 > maxSdMs { return refused(.inconsistent, rate: rate, used: kept.count, eligible: eligible) }
        return EcgPulseArrivalResult(status: .measured, opticalRateHz: rate, meanMs: mean * 1000.0,
                                     sdMs: sd * 1000.0, beatsUsed: kept.count, beatsEligible: eligible)
    }

    /// Windows in time order, split where one does not follow its predecessor.
    /// Kotlin twin: `EcgPulseArrival.group`.
    private static func group(_ windows: [EcgOpticalWindow]) -> [[EcgOpticalWindow]] {
        let sorted = windows.filter { !$0.values.isEmpty }.sorted { $0.time < $1.time }
        var out = [[EcgOpticalWindow]]()
        for window in sorted {
            if let last = out.last?.last, window.burst == last.burst, window.values.count == last.values.count,
               window.time - last.time > 0.5, window.time - last.time < 1.5 {
                out[out.count - 1].append(window)
            } else {
                out.append([window])
            }
        }
        return out
    }

    /// Kotlin twin: `EcgPulseArrival.end`.
    private static func end(_ run: Run, rate: Double) -> Double {
        run.start + Double(run.values.count - 1) / rate
    }

    /// Catmull-Rom value and slope (per second) at time `t` inside the run.
    /// Kotlin twin: `EcgPulseArrival.sample`.
    private static func sample(_ run: Run, rate: Double, t: Double) -> (value: Double, slope: Double) {
        let n = run.values.count
        let at = (t - run.start) * rate
        var i = Int(at)
        if i < 0 { i = 0 }
        if i > n - 2 { i = n - 2 }
        let u = at - Double(i)
        let p1 = run.values[i]
        let p2 = run.values[i + 1]
        let p0 = i > 0 ? run.values[i - 1] : p1
        let p3 = i + 2 < n ? run.values[i + 2] : p2
        let a = -p0 + p2
        let b = 2.0 * p0 - 5.0 * p1 + 4.0 * p2 - p3
        let c = -p0 + 3.0 * p1 - 3.0 * p2 + p3
        let value = 0.5 * (2.0 * p1 + a * u + b * u * u + c * u * u * u)
        let slope = 0.5 * (a + 2.0 * b * u + 3.0 * c * u * u) * rate
        return (value, slope)
    }

    /// Median interval between steep upstrokes, used only to check the measured rate.
    /// Kotlin twin: `EcgPulseArrival.pulseInterval`.
    private static func pulseInterval(_ runs: [Run], rate: Double, expected: Double) -> Double? {
        var intervals = [Double]()
        let separation = max(0.25, 0.6 * expected)
        for run in runs {
            let n = run.values.count
            if n < 3 { continue }
            var rises = [Double](repeating: 0, count: n)
            for i in 1..<(n - 1) { rises[i] = (run.values[i + 1] - run.values[i - 1]) / 2.0 }
            let ordered = rises.sorted()
            let strong = 0.4 * ordered[(n - 1) * 95 / 100]
            if strong <= 0 { continue }
            var peaks = [(time: Double, rise: Double)]()
            for i in 1..<(n - 1) where rises[i] > strong && rises[i] > rises[i - 1] && rises[i] >= rises[i + 1] {
                // Parabolic refinement between samples.
                let den = rises[i - 1] - 2.0 * rises[i] + rises[i + 1]
                let shift = den < 0 ? 0.5 * (rises[i - 1] - rises[i + 1]) / den : 0
                let time = (Double(i) + shift) / rate
                if let last = peaks.last, time - last.time < separation {
                    if rises[i] > last.rise { peaks[peaks.count - 1] = (time, rises[i]) }
                } else {
                    peaks.append((time, rises[i]))
                }
            }
            if peaks.count < 2 { continue }
            for i in 1..<peaks.count {
                let d = peaks[i].time - peaks[i - 1].time
                if d >= 0.27 && d <= 2.0 { intervals.append(d) }
            }
        }
        if intervals.count < 5 { return nil }
        return median(intervals.sorted())
    }

    /// Intersecting tangents: where the tangent at the steepest rise after the R peak meets the level of
    /// the minimum before it.
    /// Kotlin twin: `EcgPulseArrival.foot`.
    private static func foot(_ run: Run, rate: Double, r: Double) -> (delay: Double, height: Double)? {
        let from = r + 0.08
        let count = Int(0.57 / gridStep)
        var best = 0.0
        var at = -1
        for i in 0...count {
            let s = sample(run, rate: rate, t: from + Double(i) * gridStep).slope
            if s > best {
                best = s
                at = i
            }
        }
        // A maximum at the edge of the search belongs to a rise outside it.
        if at <= 0 || at >= count { return nil }
        let steep = from + Double(at) * gridStep
        let top = sample(run, rate: rate, t: steep).value
        var low = top
        var t = steep
        while t >= r && t >= steep - 0.30 && t >= run.start {
            let v = sample(run, rate: rate, t: t).value
            if v < low { low = v }
            t -= gridStep
        }
        var high = top
        t = steep
        let limit = min(steep + 0.35, end(run, rate: rate))
        while t <= limit {
            let v = sample(run, rate: rate, t: t).value
            if v > high { high = v }
            t += gridStep
        }
        if high - low <= 0 { return nil }
        let crossing = steep - (top - low) / best
        return (crossing - r, high - low)
    }

    /// `sorted` must be ascending.
    /// Kotlin twin: `EcgPulseArrival.median`.
    private static func median(_ sorted: [Double]) -> Double {
        if sorted.isEmpty { return 0 }
        let m = sorted.count / 2
        return sorted.count % 2 == 1 ? sorted[m] : (sorted[m - 1] + sorted[m]) / 2.0
    }
}
