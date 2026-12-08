import Foundation

// MARK: - Averaged-beat morphology
//
// One template beat per capture, then wave edges on that template. Only + - * / and sqrt on Double in a
// fixed order, so this file and its Kotlin twin (`com.noop.analytics.EcgMorphology`) produce identical
// output. `Tools/ecg_morphology_validate.py` compiles this file on its own, so keep it dependency-free.
//
// Amplitude is the strap's own units. Intervals are timing estimates from one lead of unknown polarity and
// scale: nothing here is a medical measurement, and no normal ranges are applied. See docs/ECG_CAPTURES.md.

public struct EcgMorphology: Equatable, Sendable {
    /// Positions in `template`; nil when the wave could not be delineated.
    public struct Fiducials: Equatable, Sendable {
        public let pOnset: Int?
        public let pPeak: Int?
        public let pOffset: Int?
        public let qrsOnset: Int?
        public let qrsOffset: Int?
        public let tPeak: Int?
        public let tOffset: Int?

        public init(pOnset: Int?, pPeak: Int?, pOffset: Int?, qrsOnset: Int?, qrsOffset: Int?,
                    tPeak: Int?, tOffset: Int?) {
            self.pOnset = pOnset
            self.pPeak = pPeak
            self.pOffset = pOffset
            self.qrsOnset = qrsOnset
            self.qrsOffset = qrsOffset
            self.tPeak = tPeak
            self.tOffset = tOffset
        }
    }

    /// The averaged beat, baseline removed, in the strap's units.
    public let template: [Double]
    /// Index of the R peak in `template`.
    public let rIndex: Int
    public let rateHz: Double
    /// Beats averaged, out of `beatsConsidered` that had a whole window.
    public let beatsUsed: Int
    public let beatsConsidered: Int
    public let fiducials: Fiducials
    public let prMs: Double?
    public let qrsMs: Double?
    public let qtMs: Double?
    public let qtcBazettMs: Double?
    /// The value `ecgCapture.qtcMs` stores.
    public let qtcFridericiaMs: Double?
    /// 0...1, how clearly a P wave recurs before the QRS across the averaged beats.
    public let pWaveScore: Double

    public init(template: [Double], rIndex: Int, rateHz: Double, beatsUsed: Int, beatsConsidered: Int,
                fiducials: Fiducials, prMs: Double?, qrsMs: Double?, qtMs: Double?, qtcBazettMs: Double?,
                qtcFridericiaMs: Double?, pWaveScore: Double) {
        self.template = template
        self.rIndex = rIndex
        self.rateHz = rateHz
        self.beatsUsed = beatsUsed
        self.beatsConsidered = beatsConsidered
        self.fiducials = fiducials
        self.prMs = prMs
        self.qrsMs = qrsMs
        self.qtMs = qtMs
        self.qtcBazettMs = qtcBazettMs
        self.qtcFridericiaMs = qtcFridericiaMs
        self.pWaveScore = pWaveScore
    }
}

/// One contiguous stretch of usable samples and the R peaks inside it.
public struct EcgStretch: Equatable, Sendable {
    public let samples: [Double]
    public let peaks: [Int]

    public init(samples: [Double], peaks: [Int]) {
        self.samples = samples
        self.peaks = peaks
    }
}

public enum EcgMorphologyAnalyzer {
    public static let minRateHz = 100.0
    /// Fewest beats an average is built from.
    public static let minBeats = 8
    public static let maxBeats = 400
    /// A beat correlating less than this with the median beat is left out of the average.
    public static let minBeatCorrelation = 0.85
    /// Below this score no PR interval is reported.
    public static let minPWaveScoreForPr = 0.35

    static let preSeconds = 0.35
    static let minPostSeconds = 0.40
    static let maxPostSeconds = 0.70

    /// Nil when the rate is too low or too few alike beats exist. `rateHz` must be a calibrated rate.
    /// Kotlin twin: `EcgMorphologyAnalyzer.analyze`.
    public static func analyze(stretches: [EcgStretch], rateHz: Double) -> EcgMorphology? {
        guard rateHz >= minRateHz, rateHz.isFinite else { return nil }
        var intervals = [Double]()
        for stretch in stretches where stretch.peaks.count > 1 {
            for i in 1..<stretch.peaks.count {
                let seconds = Double(stretch.peaks[i] - stretch.peaks[i - 1]) / rateHz
                if seconds >= 0.27 && seconds <= 2.0 { intervals.append(seconds) }
            }
        }
        if intervals.isEmpty { return nil }
        let rr = median(intervals)
        let pre = Int(rateHz * preSeconds)
        let post = Int(rateHz * min(maxPostSeconds, max(minPostSeconds, 0.75 * rr)))
        let length = pre + post

        var beats = [[Double]]()
        for stretch in stretches {
            if beats.count >= maxBeats { break }
            let flat = removeBaseline(smooth(stretch.samples, rateHz: rateHz), peaks: stretch.peaks, rateHz: rateHz)
            for r in stretch.peaks where r - pre >= 0 && r + post <= flat.count {
                if beats.count >= maxBeats { break }
                beats.append(Array(flat[(r - pre)..<(r + post)]))
            }
        }
        if beats.count < minBeats { return nil }

        let reference = pointwise(beats, length: length, trim: 0.5)
        let from = max(0, pre - Int(rateHz * 0.10))
        let to = min(length, pre + Int(rateHz * 0.40))
        var kept = [[Double]]()
        for beat in beats where correlation(beat, reference, from, to) >= minBeatCorrelation {
            kept.append(beat)
        }
        if kept.count < minBeats || kept.count * 2 < beats.count { return nil }
        let template = pointwise(kept, length: length, trim: 0.2)

        let score = pWaveScore(kept, template: template, r: pre, rateHz: rateHz)
        let found = delineate(template, r: pre, rrSeconds: rr, rateHz: rateHz,
                              wantsP: score >= minPWaveScoreForPr)
        // Kotlin twin: `EcgMorphologyAnalyzer.span`.
        func span(_ a: Int?, _ b: Int?, _ low: Double, _ high: Double) -> Double? {
            guard let a, let b else { return nil }
            let ms = Double(b - a) * 1000.0 / rateHz
            return ms >= low && ms <= high ? ms : nil
        }
        let pr = span(found.pOnset, found.qrsOnset, 60, 400)
        let qrs = span(found.qrsOnset, found.qrsOffset, 40, 250)
        let qt = span(found.qrsOnset, found.tOffset, 180, 700)
        return EcgMorphology(
            template: template, rIndex: pre, rateHz: rateHz, beatsUsed: kept.count,
            beatsConsidered: beats.count, fiducials: found, prMs: pr, qrsMs: qrs, qtMs: qt,
            qtcBazettMs: qt.map { $0 / rr.squareRoot() }, qtcFridericiaMs: qt.map { $0 / cubeRoot(rr) },
            pWaveScore: score)
    }

    // MARK: Preparation

    /// Two passes of a short moving average.
    /// Kotlin twin: `EcgMorphologyAnalyzer.smooth`.
    static func smooth(_ x: [Double], rateHz: Double) -> [Double] {
        let width = max(1, Int(rateHz * 0.012)) | 1
        return movingAverage(movingAverage(x, width: width), width: width)
    }

    /// Subtract the line through each beat's level just before its QRS.
    /// Kotlin twin: `EcgMorphologyAnalyzer.removeBaseline`.
    static func removeBaseline(_ x: [Double], peaks: [Int], rateHz: Double) -> [Double] {
        let back = Int(rateHz * 0.100)
        let near = Int(rateHz * 0.060)
        var at = [Int]()
        var level = [Double]()
        for r in peaks where r - back >= 0 && r - near < x.count && r - near > r - back {
            at.append(r - (back + near) / 2)
            level.append(median(Array(x[(r - back)..<(r - near)])))
        }
        if at.isEmpty { return x }
        var out = x
        var k = 0
        for i in 0..<x.count {
            while k + 1 < at.count && i >= at[k + 1] { k += 1 }
            var base = level[k]
            if i > at[k] && k + 1 < at.count {
                base += (level[k + 1] - level[k]) * Double(i - at[k]) / Double(at[k + 1] - at[k])
            }
            out[i] = x[i] - base
        }
        return out
    }

    /// Per-position mean of the beats after dropping `trim` of the values at each end; 0.5 is the median.
    /// Kotlin twin: `EcgMorphologyAnalyzer.pointwise`.
    private static func pointwise(_ beats: [[Double]], length: Int, trim: Double) -> [Double] {
        var out = [Double](repeating: 0, count: length)
        var column = [Double](repeating: 0, count: beats.count)
        let n = beats.count
        var drop = Int(Double(n) * trim)
        if drop * 2 >= n { drop = (n - 1) / 2 }
        for i in 0..<length {
            for k in 0..<n { column[k] = beats[k][i] }
            column.sort()
            var sum = 0.0
            for k in drop..<(n - drop) { sum += column[k] }
            out[i] = sum / Double(n - 2 * drop)
        }
        return out
    }

    // MARK: P-wave score

    /// Two things must hold for a P wave to be called present, and the score is their product:
    /// repeatability (the average of the odd beats and of the even beats show the same shape in the window
    /// 250 to 80 ms before R) and size (that shape's height against the QRS height). Fibrillatory activity
    /// is not locked to the beat, so it fails the first and averages away in the second.
    /// Kotlin twin: `EcgMorphologyAnalyzer.pWaveScore`.
    private static func pWaveScore(_ beats: [[Double]], template: [Double], r: Int, rateHz: Double) -> Double {
        let from = max(0, r - Int(rateHz * 0.250))
        let to = r - Int(rateHz * 0.080)
        let qrsFrom = max(0, r - Int(rateHz * 0.060))
        let qrsTo = min(template.count, r + Int(rateHz * 0.080))
        if to - from < 4 || qrsTo - qrsFrom < 4 { return 0 }
        var odd = [[Double]]()
        var even = [[Double]]()
        for (k, beat) in beats.enumerated() {
            if k % 2 == 0 { even.append(beat) } else { odd.append(beat) }
        }
        if odd.isEmpty || even.isEmpty { return 0 }
        let a = detrend(Array(pointwise(odd, length: template.count, trim: 0.2)[from..<to]))
        let b = detrend(Array(pointwise(even, length: template.count, trim: 0.2)[from..<to]))
        let whole = detrend(Array(template[from..<to]))
        let repeatability = correlation(a, b, 0, a.count)
        let qrsHeight = peakToPeak(Array(template[qrsFrom..<qrsTo]))
        if qrsHeight <= 0 { return 0 }
        let ratio = peakToPeak(whole) / qrsHeight
        let size = clamp((ratio - sizeFloor) / (sizeFull - sizeFloor))
        return clamp((repeatability - 0.5) / 0.4) * size
    }

    /// P height over QRS height at which the size factor starts and saturates.
    static let sizeFloor = 0.02
    static let sizeFull = 0.07

    // MARK: Delineation

    /// Kotlin twin: `EcgMorphologyAnalyzer.delineate`.
    private static func delineate(_ x: [Double], r: Int, rrSeconds: Double, rateHz: Double,
                                  wantsP: Bool) -> EcgMorphology.Fiducials {
        let n = x.count
        let slope = derivative(x, step: max(1, Int(rateHz * 0.004)))
        let near = Int(rateHz * 0.060)
        let quiet = max(2, Int(rateHz * 0.020))
        let up = strongest(slope, max(0, r - near), r + 1)
        let down = strongest(slope, r, min(n, r + near + 1))
        let steepest = max(abs(slope[up]), abs(slope[down]))
        var qrsOnset: Int?
        var qrsOffset: Int?
        if steepest > 0 {
            // A noisy average may never get as flat as the strict threshold: relax it only then.
            for relax in [1.0, 2.0] where qrsOnset == nil {
                qrsOnset = settle(slope, from: up, step: -1, limit: max(0, r - Int(rateHz * 0.140)),
                                  below: relax * onsetFraction * steepest, run: quiet)
            }
            for relax in [1.0, 2.0] where qrsOffset == nil {
                qrsOffset = settle(slope, from: down, step: 1, limit: min(n - 1, r + Int(rateHz * 0.170)),
                                   below: relax * offsetFraction * steepest, run: quiet)
            }
        }
        guard let on = qrsOnset else {
            return EcgMorphology.Fiducials(pOnset: nil, pPeak: nil, pOffset: nil, qrsOnset: nil,
                                           qrsOffset: qrsOffset, tPeak: nil, tOffset: nil)
        }
        let isoFrom = max(0, on - Int(rateHz * 0.016))
        var iso = 0.0
        for i in isoFrom...on { iso += x[i] }
        iso /= Double(on - isoFrom + 1)

        var tPeak: Int?
        var tOffset: Int?
        if let off = qrsOffset {
            let wide = movingAverage(x, width: max(1, Int(rateHz * 0.040)) | 1)
            let lo = off + Int(rateHz * 0.060)
            let hi = min(n - 1, r + Int(rateHz * min(maxPostSeconds, 0.65 * rrSeconds)))
            if hi - lo > Int(rateHz * 0.040) {
                var peak = lo
                for i in lo...hi where abs(wide[i] - iso) > abs(wide[peak] - iso) { peak = i }
                // A maximum at either end of the search is the shoulder of something else, not a T wave.
                if peak > lo && peak < hi {
                    tPeak = peak
                    tOffset = tangentCrossing(wide, from: peak, to: min(n - 1, peak + Int(rateHz * 0.160)),
                                              level: iso - tOvershoot * (wide[peak] - iso), rateHz: rateHz, limit: n - 1)
                }
            }
        }

        var pOnset: Int?
        var pPeak: Int?
        var pOffset: Int?
        if wantsP {
            var lo = max(0, r - Int(rateHz * 0.320))
            // At a fast rate the previous beat's T wave reaches into the search: start after where it ends.
            if let end = tOffset {
                lo = max(lo, min(end - Int(rrSeconds * rateHz), on - Int(rateHz * 0.100)))
            }
            let hi = on - Int(rateHz * 0.030)
            if hi - lo > Int(rateHz * 0.060) {
                let wide = movingAverage(x, width: max(1, Int(rateHz * 0.020)) | 1)
                // Measured against the line joining the window ends, so a sloping segment is not a wave.
                var peak = lo
                var best = 0.0
                for i in lo...hi {
                    let line = wide[lo] + (wide[hi] - wide[lo]) * Double(i - lo) / Double(hi - lo)
                    if abs(wide[i] - line) > best {
                        best = abs(wide[i] - line)
                        peak = i
                    }
                }
                if peak > lo && peak < hi {
                    pPeak = peak
                    let pSlope = derivative(wide, step: max(1, Int(rateHz * 0.004)))
                    let rise = strongest(pSlope, max(lo, peak - Int(rateHz * 0.060)), peak + 1)
                    let fall = strongest(pSlope, peak, min(on, peak + Int(rateHz * 0.060)) + 1)
                    pOnset = settle(pSlope, from: rise, step: -1, limit: max(0, peak - Int(rateHz * 0.120)),
                                    below: pFraction * abs(pSlope[rise]), run: quiet)
                    pOffset = settle(pSlope, from: fall, step: 1, limit: on,
                                     below: pFraction * abs(pSlope[fall]), run: quiet)
                }
            }
        }
        return EcgMorphology.Fiducials(pOnset: pOnset, pPeak: pPeak, pOffset: pOffset, qrsOnset: on,
                                       qrsOffset: qrsOffset, tPeak: tPeak, tOffset: tOffset)
    }

    /// Slope below these fractions of the steepest QRS (or P) slope counts as flat.
    static let onsetFraction = 0.05
    static let offsetFraction = 0.05
    static let pFraction = 0.30
    /// The tangent is followed this far past the PQ level, as a fraction of the T height.
    static let tOvershoot = 0.10

    /// Walking from `from` towards `limit`, the first point that starts `run` flat samples.
    /// Kotlin twin: `EcgMorphologyAnalyzer.settle`.
    private static func settle(_ slope: [Double], from: Int, step: Int, limit: Int, below: Double,
                               run: Int) -> Int? {
        var i = from
        var count = 0
        while step < 0 ? i >= limit : i <= limit {
            if abs(slope[i]) <= below {
                count += 1
                if count >= run { return i - step * (run - 1) }
            } else {
                count = 0
            }
            i += step
        }
        return nil
    }

    /// Where the tangent at the steepest point of a wave's falling limb meets `level`.
    /// Kotlin twin: `EcgMorphologyAnalyzer.tangentCrossing`.
    private static func tangentCrossing(_ x: [Double], from: Int, to: Int, level: Double, rateHz: Double,
                                        limit: Int) -> Int? {
        let slope = derivative(x, step: max(1, Int(rateHz * 0.008)))
        let falling = x[from] >= level ? -1.0 : 1.0
        var at = from
        for i in from...to where falling * slope[i] > falling * slope[at] { at = i }
        if falling * slope[at] <= 0 { return nil }
        let crossing = Double(at) + (level - x[at]) / slope[at]
        if !crossing.isFinite || crossing < Double(at) || crossing > Double(limit) { return nil }
        return Int(crossing + 0.5)
    }

    // MARK: Small helpers

    /// Kotlin twin: `EcgMorphologyAnalyzer.derivative`.
    private static func derivative(_ x: [Double], step: Int) -> [Double] {
        let n = x.count
        var out = [Double](repeating: 0, count: n)
        if n <= 2 * step { return out }
        for i in step..<(n - step) { out[i] = (x[i + step] - x[i - step]) / Double(2 * step) }
        return out
    }

    /// Index in `from..<to` of the largest magnitude.
    /// Kotlin twin: `EcgMorphologyAnalyzer.strongest`.
    private static func strongest(_ x: [Double], _ from: Int, _ to: Int) -> Int {
        var at = from
        for i in from..<to where abs(x[i]) > abs(x[at]) { at = i }
        return at
    }

    /// Kotlin twin: `EcgMorphologyAnalyzer.detrend`.
    private static func detrend(_ x: [Double]) -> [Double] {
        let n = x.count
        if n < 2 { return x }
        let meanI = Double(n - 1) / 2.0
        var meanX = 0.0
        for v in x { meanX += v }
        meanX /= Double(n)
        var num = 0.0
        var den = 0.0
        for i in 0..<n {
            let di = Double(i) - meanI
            num += di * (x[i] - meanX)
            den += di * di
        }
        let slope = num / den
        var out = [Double](repeating: 0, count: n)
        for i in 0..<n { out[i] = x[i] - meanX - slope * (Double(i) - meanI) }
        return out
    }

    /// Pearson correlation over `from..<to`; 0 when either side is flat.
    /// Kotlin twin: `EcgMorphologyAnalyzer.correlation`.
    private static func correlation(_ a: [Double], _ b: [Double], _ from: Int, _ to: Int) -> Double {
        let n = Double(to - from)
        if to - from < 2 { return 0 }
        var ma = 0.0
        var mb = 0.0
        for i in from..<to {
            ma += a[i]
            mb += b[i]
        }
        ma /= n
        mb /= n
        var ab = 0.0
        var aa = 0.0
        var bb = 0.0
        for i in from..<to {
            ab += (a[i] - ma) * (b[i] - mb)
            aa += (a[i] - ma) * (a[i] - ma)
            bb += (b[i] - mb) * (b[i] - mb)
        }
        let den = (aa * bb).squareRoot()
        return den > 0 ? ab / den : 0
    }

    /// Kotlin twin: `EcgMorphologyAnalyzer.peakToPeak`.
    private static func peakToPeak(_ x: [Double]) -> Double {
        var low = x[0]
        var high = x[0]
        for v in x {
            if v < low { low = v }
            if v > high { high = v }
        }
        return high - low
    }

    /// Kotlin twin: `EcgMorphologyAnalyzer.clamp`.
    private static func clamp(_ v: Double) -> Double { min(1.0, max(0.0, v)) }

    /// Newton's method with a fixed number of steps, so both platforms round the same way.
    /// Kotlin twin: `EcgMorphologyAnalyzer.cubeRoot`.
    static func cubeRoot(_ v: Double) -> Double {
        if v <= 0 { return 0 }
        var y = v < 1 ? 1.0 : v
        for _ in 0..<40 { y = (2.0 * y + v / (y * y)) / 3.0 }
        return y
    }

    /// Centred moving average; the window is truncated at both ends.
    /// Kotlin twin: `EcgMorphologyAnalyzer.movingAverage`.
    private static func movingAverage(_ x: [Double], width: Int) -> [Double] {
        let n = x.count
        var prefix = [Double](repeating: 0, count: n + 1)
        for i in 0..<n { prefix[i + 1] = prefix[i] + x[i] }
        let half = width / 2
        var out = [Double](repeating: 0, count: n)
        for i in 0..<n {
            let lo = max(0, i - half)
            let hi = min(n, i + half + 1)
            out[i] = (prefix[hi] - prefix[lo]) / Double(hi - lo)
        }
        return out
    }

    /// Kotlin twin: `EcgMorphologyAnalyzer.median`.
    private static func median(_ x: [Double]) -> Double {
        if x.isEmpty { return 0 }
        let s = x.sorted()
        let m = s.count / 2
        return s.count % 2 == 1 ? s[m] : (s[m - 1] + s[m]) / 2.0
    }
}
