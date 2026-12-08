import Foundation

// MARK: - R-peak detection (Pan-Tompkins style)
//
// Band-pass, derivative, squaring, moving-window integration, adaptive signal/noise thresholds, a
// refractory period, T-wave rejection and search-back. Everything is parameterised by the sample rate.
//
// Only + - * / on Double in a fixed order, and no trigonometry: the band-pass is a pair of moving
// averages, so this file and its Kotlin twin (`com.noop.analytics.EcgBeatDetector`) produce identical
// output. `Tools/ecg_validate.py` compiles this file on its own, so keep it dependency-free.
//
// Not a medical measurement. It finds the sharpest deflection per beat in an uncalibrated signal.

/// Beats found in one contiguous run of samples.
public struct EcgBeats: Equatable, Sendable {
    /// Sample index of each R peak, ascending.
    public let peaks: [Int]
    /// 0...1 per peak: how far its integrated energy stood above the noise level.
    public let confidences: [Double]
    /// Interval between neighbouring peaks in milliseconds; one fewer than `peaks`.
    public let rrMs: [Double]

    public init(peaks: [Int], confidences: [Double], rrMs: [Double]) {
        self.peaks = peaks
        self.confidences = confidences
        self.rrMs = rrMs
    }

    public static let empty = EcgBeats(peaks: [], confidences: [], rrMs: [])
}

public enum EcgBeatDetector {
    /// Below this the QRS complex is too coarsely sampled to locate.
    public static let minRateHz = 50.0

    private struct Candidate {
        let index: Int
        let value: Double
    }

    /// Kotlin twin: `EcgBeatDetector.detect`.
    public static func detect(samples: [Double], rateHz: Double) -> EcgBeats {
        let n = samples.count
        guard rateHz >= minRateHz, rateHz.isFinite, Double(n) >= rateHz * 2.0 else { return .empty }

        let lowWidth = odd(Int(rateHz * 0.030))
        let highWidth = odd(Int(rateHz * 0.160))
        let smoothed = movingAverage(samples, width: lowWidth)
        let baseline = movingAverage(smoothed, width: highWidth)
        var band = [Double](repeating: 0, count: n)
        for i in 0..<n { band[i] = smoothed[i] - baseline[i] }

        let step = max(1, Int(rateHz * 0.005))
        var slope = [Double](repeating: 0, count: n)
        var energy = [Double](repeating: 0, count: n)
        if n > 4 * step {
            for i in (2 * step)..<(n - 2 * step) {
                let d = (2.0 * band[i + 2 * step] + band[i + step] - band[i - step] - 2.0 * band[i - 2 * step]) / 8.0
                slope[i] = d < 0 ? -d : d
                energy[i] = d * d
            }
        }
        let integrated = movingAverage(energy, width: odd(Int(rateHz * 0.150)))

        let refractory = max(1, Int(rateHz * 0.200))
        let candidates = localMaxima(integrated, minSeparation: refractory)
        if candidates.isEmpty { return .empty }

        // Learned from the whole run, one maximum per second, so a settling artefact at the start does
        // not set the scale for everything after it.
        let second = max(1, Int(rateHz))
        var maxima = [Double]()
        var at = 0
        while at < n {
            var best = 0.0
            for i in at..<min(n, at + second) where integrated[i] > best { best = integrated[i] }
            maxima.append(best)
            at += second
        }
        var spk = median(maxima) * 0.6
        var npk = median(integrated)
        if spk <= npk { spk = npk * 2.0 }
        if spk <= 0 { return .empty }

        let tWindow = Int(rateHz * 0.360)
        let slopeHalf = max(1, Int(rateHz * 0.075))
        var beats = [Candidate]()
        var confidence = [Double]()
        var skipped = [Candidate]()
        var recentRR = [Int]()
        var quietSince = 0

        // Kotlin twin: `EcgBeatDetector.threshold`.
        func threshold() -> Double { npk + 0.25 * (spk - npk) }
        // Kotlin twin: `EcgBeatDetector.confidenceOf`.
        func confidenceOf(_ v: Double) -> Double {
            let span = spk - npk
            if span <= 0 { return 0 }
            return min(1.0, max(0.0, (v - npk) / span))
        }
        // Kotlin twin: `EcgBeatDetector.maxSlope`.
        func maxSlope(_ index: Int) -> Double {
            var best = 0.0
            for i in max(0, index - slopeHalf)...min(n - 1, index + slopeHalf) where slope[i] > best { best = slope[i] }
            return best
        }
        // Kotlin twin: `EcgBeatDetector.accept`.
        func accept(_ c: Candidate, weight: Double) {
            if let last = beats.last {
                recentRR.append(c.index - last.index)
                if recentRR.count > 8 { recentRR.removeFirst() }
            }
            confidence.append(confidenceOf(c.value))
            beats.append(c)
            spk = weight * c.value + (1.0 - weight) * spk
            quietSince = c.index
        }
        // A beat the threshold missed: the strongest skipped candidate in an over-long interval.
        // Kotlin twin: `EcgBeatDetector.searchBack`.
        func searchBack(until index: Int) {
            while let last = beats.last, !recentRR.isEmpty {
                var sum = 0
                for rr in recentRR { sum += rr }
                let average = Double(sum) / Double(recentRR.count)
                if Double(index - last.index) <= 1.66 * average { return }
                var best: Candidate?
                for c in skipped where c.index - last.index > refractory && index - c.index > refractory {
                    if best == nil || c.value > best!.value { best = c }
                }
                guard let found = best, found.value > 0.5 * threshold() else { return }
                accept(found, weight: 0.25)
                skipped.removeAll { $0.index <= found.index }
            }
        }

        for c in candidates {
            if c.value <= 0 { continue }
            searchBack(until: c.index)
            // Nothing for three seconds: the signal level was learned too high, so let it fall.
            if Double(c.index - quietSince) > rateHz * 3.0 {
                spk = max(spk * 0.5, npk * 2.0)
                quietSince = c.index
            }
            var isBeat = c.value > threshold()
            if isBeat, let last = beats.last, c.index - last.index < tWindow,
               maxSlope(c.index) < 0.5 * maxSlope(last.index) {
                isBeat = false
            }
            if isBeat {
                accept(c, weight: 0.125)
                skipped.removeAll()
            } else {
                npk = 0.125 * c.value + 0.875 * npk
                skipped.append(c)
            }
        }
        searchBack(until: n - 1)
        if beats.isEmpty { return .empty }

        return refine(beats: beats.map { $0.index }, confidences: confidence, band: band,
                      rateHz: rateHz, refractory: refractory)
    }

    /// Move each beat onto the band-passed extremum, using the polarity the run mostly shows, so every
    /// beat is marked at the same point of the complex.
    /// Kotlin twin: `EcgBeatDetector.refine`.
    private static func refine(beats: [Int], confidences: [Double], band: [Double], rateHz: Double,
                               refractory: Int) -> EcgBeats {
        let n = band.count
        let half = max(1, Int(rateHz * 0.100))
        var polarity = 0
        for b in beats {
            var best = 0.0
            for i in max(0, b - half)...min(n - 1, b + half) {
                if (band[i] < 0 ? -band[i] : band[i]) > (best < 0 ? -best : best) { best = band[i] }
            }
            polarity += best < 0 ? -1 : 1
        }
        let sign = polarity < 0 ? -1.0 : 1.0
        var peaks = [Int]()
        var conf = [Double]()
        for (k, b) in beats.enumerated() {
            let lo = max(0, b - half)
            var at = lo
            var best = sign * band[lo]
            for i in lo...min(n - 1, b + half) where sign * band[i] > best {
                best = sign * band[i]
                at = i
            }
            if let last = peaks.last, at - last <= refractory {
                if confidences[k] > conf[conf.count - 1] {
                    peaks[peaks.count - 1] = at
                    conf[conf.count - 1] = confidences[k]
                }
                continue
            }
            peaks.append(at)
            conf.append(confidences[k])
        }
        var rr = [Double]()
        if peaks.count > 1 {
            for i in 1..<peaks.count { rr.append(Double(peaks[i] - peaks[i - 1]) * 1000.0 / rateHz) }
        }
        return EcgBeats(peaks: peaks, confidences: conf, rrMs: rr)
    }

    /// Kotlin twin: `EcgBeatDetector.odd`.
    private static func odd(_ v: Int) -> Int { max(1, v) | 1 }

    /// Centred moving average; the window is truncated at both ends.
    /// Kotlin twin: `EcgBeatDetector.movingAverage`.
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

    /// Local maxima no closer than `minSeparation`; of two that are, the larger survives.
    /// Kotlin twin: `EcgBeatDetector.localMaxima`.
    private static func localMaxima(_ x: [Double], minSeparation: Int) -> [Candidate] {
        var out = [Candidate]()
        if x.count < 3 { return out }
        for i in 1..<(x.count - 1) where x[i] > x[i - 1] && x[i] >= x[i + 1] {
            if let last = out.last, i - last.index < minSeparation {
                if x[i] > last.value { out[out.count - 1] = Candidate(index: i, value: x[i]) }
            } else {
                out.append(Candidate(index: i, value: x[i]))
            }
        }
        return out
    }

    /// Kotlin twin: `EcgBeatDetector.median`.
    private static func median(_ x: [Double]) -> Double {
        if x.isEmpty { return 0 }
        let s = x.sorted()
        let m = s.count / 2
        return s.count % 2 == 1 ? s[m] : (s[m - 1] + s[m]) / 2.0
    }
}
