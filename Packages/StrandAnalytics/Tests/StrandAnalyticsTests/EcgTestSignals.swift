import Foundation
import WhoopProtocol

/// Synthetic ECG built from + - * / only, so the Kotlin tests can generate the identical samples.
enum EcgTestSignals {
    static func lcg(_ state: inout UInt64) -> Int {
        state = (state &* 1_103_515_245 &+ 12_345) % 2_147_483_648
        return Int(state >> 16)
    }

    /// Parabolic bump of `half` seconds either side of `centre`.
    private static func bump(_ t: Double, _ centre: Double, _ half: Double, _ height: Double) -> Double {
        let d = (t - centre) / half
        return d > -1 && d < 1 ? height * (1 - d * d) : 0
    }

    /// Returns the samples and the true R-peak sample indices.
    static func ecg(bpm: Double, rate: Double, seconds: Double, noise: Int = 40, wander: Double = 600,
                    polarity: Double = 1, seed: UInt64 = 7) -> (samples: [Int32], peaks: [Int]) {
        var state = seed
        let period = 60.0 / bpm
        var beats = [Double]()
        var at = 0.5
        while at < seconds - 0.2 {
            beats.append(at)
            at += period
        }
        var out = [Int32]()
        let n = Int(seconds * rate)
        for i in 0..<n {
            let t = Double(i) / rate
            var v = 0.0
            let k = Int((t - 0.5) / period)
            for j in max(0, k - 1)...(k + 1) where j < beats.count {
                let r = beats[j]
                let qt = min(0.30, period * 0.45)
                v += bump(t, r - 0.16, 0.05, 120)
                v += bump(t, r - 0.035, 0.015, -150)
                v += bump(t, r, 0.025, 1200)
                v += bump(t, r + 0.035, 0.015, -250)
                v += bump(t, r + qt * 0.85, 0.09, 300)
            }
            let phase = (t / 3.3) - Double(Int(t / 3.3))
            v += wander * (phase < 0.5 ? phase * 4 - 1 : 3 - phase * 4)
            v *= polarity
            if noise > 0 { v += Double(lcg(&state) % (2 * noise + 1) - noise) }
            out.append(Int32(v))
        }
        return (out, beats.filter { $0 < seconds }.map { Int(($0 * rate).rounded()) })
    }

    /// Cut a signal into records whose clock advances with the sample count at `rate`.
    static func records(_ samples: [Int32], rate: Double, perRecord: Int, averageHR: UInt8 = 0,
                        contact: Bool = true, kind: EcgRecordKind = .r16) -> [EcgRecord] {
        var out = [EcgRecord]()
        var i = 0
        var seq: UInt32 = 100
        while i + perRecord <= samples.count {
            let time = 1_000_000.0 + Double(i) / rate
            let whole = UInt32(time)
            out.append(EcgRecord(kind: kind, sequence: seq, strapSeconds: whole,
                                 subseconds: UInt16((time - Double(whole)) * 32768),
                                 samples: Array(samples[i..<(i + perRecord)]),
                                 sampleFlags: [UInt8](repeating: 0, count: perRecord),
                                 qualityRaw: 3, contact: contact, unreadableRaw: 0, averageHR: averageHR,
                                 liveHR: 0))
            i += perRecord
            seq += 1
        }
        return out
    }
}
