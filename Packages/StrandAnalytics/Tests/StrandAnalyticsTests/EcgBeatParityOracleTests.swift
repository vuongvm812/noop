import XCTest
import WhoopProtocol
@testable import StrandAnalytics

/// Synthetic ECG and optical signals built from polynomials only, so Swift and Kotlin generate the same
/// numbers.
enum EcgBeatSignals {
    static let pulseRise = 0.16
    static let pulseDecay = 0.45
    /// Onset of the T-wave, QRS and P bumps below, seconds from R.
    static let pOnset = -0.21, qrsOnset = -0.037, qrsOffset = 0.044, tOffset = 0.36

    static func bump(_ t: Double, _ centre: Double, _ half: Double) -> Double {
        let u = (t - centre) / half
        if u <= -1 || u >= 1 { return 0 }
        let v = 1 - u * u
        return v * v
    }

    /// R times in seconds, with a repeatable beat-to-beat variation.
    static func beatTimes(bpm: Double, seconds: Double, seed: UInt64) -> [Double] {
        var state = seed
        var out = [Double]()
        var t = 0.6
        while t < seconds - 0.8 {
            out.append(t)
            t += 60.0 / bpm * (0.96 + Double(EcgTestSignals.lcg(&state) % 81) / 1000.0)
        }
        return out
    }

    static func ecg(beats: [Double], rate: Double, seconds: Double, pAmplitude: Double, noise: Int,
                    seed: UInt64) -> (samples: [Double], peaks: [Int]) {
        var state = seed
        let n = Int(rate * seconds)
        var out = [Double](repeating: 0, count: n)
        var first = 0
        for i in 0..<n {
            let t = Double(i) / rate
            while first < beats.count && beats[first] < t - 0.6 { first += 1 }
            var v = 0.0
            var k = first
            while k < beats.count && beats[k] < t + 0.4 {
                let d = t - beats[k]
                v += pAmplitude * bump(d, -0.16, 0.05)
                v += -100 * bump(d, -0.025, 0.012)
                v += 1000 * bump(d, 0, 0.02)
                v += -200 * bump(d, 0.028, 0.016)
                v += 300 * bump(d, 0.26, 0.10)
                k += 1
            }
            if noise > 0 { v += Double(EcgTestSignals.lcg(&state) % (2 * noise + 1) - noise) }
            out[i] = v
        }
        return (out, beats.map { Int($0 * rate + 0.5) })
    }

    static func smoothstep(_ u: Double) -> Double { u * u * (3 - 2 * u) }

    /// One-second optical windows of 25 samples whose pulse feet (by intersecting tangents) trail the beats
    /// by `delay`. Reflective, so a pulse lowers the code.
    static func optical(beats: [Double], delay: Double, seconds: Int, phase: Double, noise: Int,
                        seed: UInt64) -> [EcgOpticalWindow] {
        var state = seed
        // The tangent at a smoothstep's midpoint meets zero a sixth of the way up the rise.
        let onsets = beats.map { $0 + delay - pulseRise / 6 }
        return (0..<seconds).map { second in
            let values = (0..<25).map { i -> Double in
                let t = Double(second) + phase + Double(i) / 25.0
                var level = 0.0
                for onset in onsets {
                    let d = t - onset
                    if d <= 0 || d >= pulseRise + pulseDecay { continue }
                    level += d < pulseRise ? smoothstep(d / pulseRise) : 1 - smoothstep((d - pulseRise) / pulseDecay)
                }
                let jitter = EcgTestSignals.lcg(&state) % (2 * noise + 1) - noise
                return 400_000 - 3_000 * level + Double(jitter)
            }
            return EcgOpticalWindow(time: Double(second) + phase, values: values, burst: 1)
        }
    }
}

/// Swift half of the pulse-arrival and morphology parity oracle. `EcgBeatParityOracleTest.kt` builds the
/// same inputs and expects the same text, byte for byte. Change both together.
final class EcgBeatParityOracleTests: XCTestCase {

    private func f(_ x: Double?) -> String { x.map { String(format: "%.9f", $0) } ?? "nil" }
    private func i(_ x: Int?) -> String { x.map(String.init) ?? "nil" }

    private func report() -> String {
        var out = [String]()
        for (name, bpm, rate, p, noise) in [("sinus", 66.0, 500.0, 150.0, 8), ("fast", 110.0, 500.0, 150.0, 8),
                                            ("slow", 48.0, 250.0, 120.0, 20), ("nop", 75.0, 437.0, 0.0, 30),
                                            ("noisy", 72.0, 500.0, 150.0, 250)] {
            let beats = EcgBeatSignals.beatTimes(bpm: bpm, seconds: 30, seed: 7)
            let signal = EcgBeatSignals.ecg(beats: beats, rate: rate, seconds: 30, pAmplitude: p, noise: noise,
                                            seed: 11)
            guard let m = EcgMorphologyAnalyzer.analyze(
                stretches: [EcgStretch(samples: signal.samples, peaks: signal.peaks)], rateHz: rate) else {
                out.append("morph \(name) nil")
                continue
            }
            var area = 0.0
            for v in m.template { area += v * v }
            let q = m.fiducials
            out.append("morph \(name) used=\(m.beatsUsed)/\(m.beatsConsidered) r=\(m.rIndex) n=\(m.template.count)"
                       + " area=\(f(area / 1e6)) fid=\(i(q.pOnset)),\(i(q.pPeak)),\(i(q.pOffset)),\(i(q.qrsOnset))"
                       + ",\(i(q.qrsOffset)),\(i(q.tPeak)),\(i(q.tOffset)) pr=\(f(m.prMs)) qrs=\(f(m.qrsMs))"
                       + " qt=\(f(m.qtMs)) qtcB=\(f(m.qtcBazettMs)) qtcF=\(f(m.qtcFridericiaMs))"
                       + " p=\(f(m.pWaveScore))")
        }
        for (name, bpm, delay, phase, noise) in [("short", 60.0, 0.15, 0.1, 10), ("mid", 72.0, 0.25, 0.5625, 10),
                                                 ("long", 90.0, 0.38, 0.875, 40), ("far", 60.0, 0.6, 0.3, 10),
                                                 ("noise", 70.0, 0.25, 0.4, 2_500)] {
            let beats = EcgBeatSignals.beatTimes(bpm: bpm, seconds: 60, seed: 5)
            var rr = [Double]()
            for k in 1..<beats.count { rr.append((beats[k] - beats[k - 1]) * 1000) }
            let windows = EcgBeatSignals.optical(beats: beats, delay: delay, seconds: 60, phase: phase,
                                                 noise: noise, seed: 13)
            let r = EcgPulseArrival.analyze(rTimes: beats, rrMs: rr, windows: windows)
            out.append("pat \(name) status=\(r.status.rawValue) rate=\(f(r.opticalRateHz)) mean=\(f(r.meanMs))"
                       + " sd=\(f(r.sdMs)) beats=\(r.beatsUsed)/\(r.beatsEligible)")
        }
        return out.joined(separator: "\n")
    }

    static let expected = """
    morph sinus used=32/32 r=175 n=517 area=10.624794643 fid=70,95,121,155,200,305,353 pr=170.000000000 qrs=90.000000000 qt=396.000000000 qtcB=414.665369209 qtcF=408.347818499 p=1.000000000
    morph fast used=53/53 r=175 n=379 area=14.443660524 fid=nil,97,121,155,200,305,355 pr=nil qrs=90.000000000 qt=400.000000000 qtcB=541.331961961 qtcF=489.398285722 p=1.000000000
    morph slow used=23/23 r=87 n=262 area=5.479854768 fid=34,47,60,77,99,152,176 pr=172.000000000 qrs=88.000000000 qt=396.000000000 qtcB=354.761240443 qtcF=368.006795660 p=1.000000000
    morph nop used=36/36 r=152 n=414 area=9.377067621 fid=nil,nil,nil,135,173,266,308 pr=nil qrs=86.956521739 qt=395.881006865 qtcB=442.355429774 qtcF=426.287368130 p=0.000000000
    morph noisy used=35/35 r=175 n=487 area=10.500527537 fid=70,95,118,156,200,306,354 pr=172.000000000 qrs=88.000000000 qt=396.000000000 qtcB=433.622851080 qtcF=420.700636463 p=1.000000000
    pat short status=measured rate=25.000000000 mean=150.798598300 sd=1.187186783 beats=59/59
    pat mid status=measured rate=25.000000000 mean=250.736925997 sd=1.065489093 beats=71/71
    pat long status=measured rate=25.000000000 mean=380.914801053 sd=2.360966604 beats=87/87
    pat far status=too_few_beats rate=25.000000000 mean=nil sd=nil beats=0/59
    pat noise status=inconsistent rate=25.000000000 mean=nil sd=nil beats=54/69
    """

    func testMatchesThePinnedOutput() {
        XCTAssertEqual(report(), Self.expected)
    }
}
