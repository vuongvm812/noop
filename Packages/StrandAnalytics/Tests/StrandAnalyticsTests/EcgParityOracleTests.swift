import XCTest
import WhoopProtocol
@testable import StrandAnalytics

/// Swift half of the ECG decode / calibration / detector / quality parity oracle. `EcgParityOracleTest.kt`
/// builds the same inputs and expects the same text, byte for byte. Change both together.
final class EcgParityOracleTests: XCTestCase {

    private func f(_ x: Double?) -> String { x.map { String(format: "%.9f", $0) } ?? "nil" }

    private func fnv(_ values: [Int]) -> String {
        var h: UInt32 = 2_166_136_261
        for v in values {
            let u = UInt32(truncatingIfNeeded: v)
            for shift in [0, 8, 16, 24] {
                h ^= (u >> UInt32(shift)) & 0xFF
                h = h &* 16_777_619
            }
        }
        return String(h, radix: 16)
    }

    /// An inner record with pseudo-random slots and status bytes.
    private func inner(revision: UInt8, seed: UInt64) -> [UInt8] {
        var state = seed
        let r16 = revision == 16
        var b = [UInt8](repeating: 0, count: r16 ? Whoop5Ecg.r16InnerLength : 228)
        for i in 0..<b.count { b[i] = UInt8(EcgTestSignals.lcg(&state) & 0xFF) }
        b[0] = r16 ? 47 : 43
        b[1] = revision
        let count = r16 ? 500 : 100
        b[24] = UInt8(count & 0xFF)
        b[25] = UInt8(count >> 8)
        return b
    }

    private func line(_ name: String, _ r: EcgRecord) -> String {
        "\(name) seq=\(r.sequence) t=\(f(r.time)) n=\(r.samples.count) samples=\(fnv(r.samples.map { Int($0) }))"
            + " flags=\(fnv(r.sampleFlags.map { Int($0) })) q=\(r.qualityRaw) contact=\(r.contact)"
            + " unreadable=\(r.unreadableRaw) hr=\(r.averageHR)/\(r.liveHR) lead=\(r.leadsOffCount.map(Int.init) ?? -1)"
            + " iq=\(fnv((r.leadsOffI + r.leadsOffQ).map { Int($0) })) score=\(f(EcgQuality.score(r).score))"
            + " issues=\(EcgQuality.score(r).issues.map(\.rawValue).joined(separator: ","))"
    }

    private func report() -> String {
        var out = [String]()
        for seed in [UInt64(1), 99] {
            out.append(line("r16", EcgRecord(Whoop5Ecg.parseR16(inner: inner(revision: 16, seed: seed))!)))
            out.append(line("r17", EcgRecord(Whoop5Ecg.parseR17(inner: inner(revision: 17, seed: seed))!)))
        }
        for (bpm, rate, polarity, noise) in [(40.0, 100.0, 1.0, 40), (72.0, 250.0, -1.0, 120), (110.0, 500.0, 1.0, 40),
                                             (180.0, 500.0, 1.0, 300), (63.0, 437.0, 1.0, 600)] {
            let signal = EcgTestSignals.ecg(bpm: bpm, rate: rate, seconds: 20, noise: noise, polarity: polarity)
            let beats = EcgBeatDetector.detect(samples: signal.samples.map { Double($0) }, rateHz: rate)
            var conf = 0.0
            for c in beats.confidences { conf += c }
            var rr = 0.0
            for v in beats.rrMs { rr += v }
            out.append("detect \(Int(bpm))@\(Int(rate)) input=\(fnv(signal.samples.map { Int($0) }))"
                       + " n=\(beats.peaks.count) peaks=\(fnv(beats.peaks)) conf=\(f(conf)) rr=\(f(rr))")
        }
        for (name, rate, clock, strapHr, rrBpm, drop) in
            [("agree", 500.0, 500.0, 66, 66.0, -1), ("slow", 250.0, 250.0, 0, 67.0, 7), ("badclock", 500.0, 400.0, 66, 66.0, -1),
             ("startup", 500.0, 500.0, 66, 66.0, -1),
             ("noref", 500.0, 500.0, 0, 0.0, -1), ("refs", 500.0, 500.0, 66, 90.0, -1)] {
            let signal = EcgTestSignals.ecg(bpm: 66, rate: rate, seconds: 24)
            var records = EcgTestSignals.records(signal.samples, rate: clock, perRecord: Int(rate), averageHR: UInt8(strapHr))
            if drop >= 0 { records.remove(at: drop) }
            if name == "startup" {
                // An empty record, a half record and one without contact.
                for (i, count, contact) in [(0, 0, false), (1, Int(rate) / 2, true), (10, Int(rate), false)] {
                    let r = records[i]
                    records[i] = EcgRecord(kind: r.kind, sequence: r.sequence, strapSeconds: r.strapSeconds,
                                           subseconds: r.subseconds, samples: Array(r.samples.prefix(count)),
                                           sampleFlags: [UInt8](repeating: 0, count: count), qualityRaw: 3,
                                           contact: contact, unreadableRaw: 0, averageHR: r.averageHR, liveHR: 0)
                }
            }
            let rr = rrBpm > 0 ? [Double](repeating: 60_000 / rrBpm, count: 20) : []
            let a = EcgCaptureAnalysis.analyze(records: records, referenceRrMs: rr)
            var scores = 0.0
            for span in a.spans { scores += span.quality.score }
            out.append("capture \(name) status=\(a.calibration.status.rawValue) rate=\(f(a.calibration.rateHz))"
                       + " conf=\(f(a.calibration.confidence)) timing=\(f(a.calibration.timingRateHz))"
                       + " wave=\(f(a.calibration.waveformHr)) quality=\(f(a.quality)) usable=\(f(a.usableSeconds))"
                       + " beats=\(a.beatCount ?? -1) hr=\(f(a.meanHr)) peaks=\(fnv(a.peaks)) scores=\(f(scores))"
                       + " runs=\(a.spans.filter(\.startsRun).count)")
        }
        return out.joined(separator: "\n")
    }

    func testMatchesTheSharedOracle() {
        let actual = report()
        if actual != Self.expected { print("ORACLE-BEGIN\n\(actual)\nORACLE-END") }
        XCTAssertEqual(actual, Self.expected)
    }

    private static let expected = """
r16 seq=3808119659 t=3187037435.975555420 n=500 samples=a4462a03 flags=d1081fe6 q=28 contact=false unreadable=49 hr=222/86 lead=182 iq=f15b45bc score=0.000000000 issues=no_contact,low_amplitude,artefact,lead_change
r17 seq=3808119659 t=3187037435.975555420 n=100 samples=b938b558 flags=ec3e6705 q=28 contact=false unreadable=49 hr=222/86 lead=-1 iq=811c9dc5 score=0.000000000 issues=no_contact,low_amplitude
r16 seq=1280641512 t=1825771243.816162109 n=500 samples=8fffbd3 flags=db6d7be5 q=112 contact=true unreadable=138 hr=246/65 lead=61 iq=33246d4b score=0.070000000 issues=noise,artefact,lead_change
r17 seq=1280641512 t=1825771243.816162109 n=100 samples=833f3008 flags=ec3e6705 q=112 contact=true unreadable=138 hr=246/65 lead=-1 iq=811c9dc5 score=0.500000000 issues=noise
detect 40@100 input=336e8fe3 n=13 peaks=daf456db conf=13.000000000 rr=18000.000000000
detect 72@250 input=9d45fb8a n=24 peaks=39d5a7bd conf=23.947852107 rr=19168.000000000
detect 110@500 input=b57832cc n=36 peaks=9d850df2 conf=35.978258968 rr=19090.000000000
detect 180@500 input=bbd151ba n=58 peaks=c7143bb0 conf=55.638603102 rr=19002.000000000
detect 63@437 input=2b462267 n=21 peaks=2fae4196 conf=20.400579638 rr=19043.478260870
capture agree status=calibrated rate=500.000000000 conf=0.995004995 timing=500.000000000 wave=65.934065934 quality=1.000000000 usable=24.000000000 beats=26 hr=65.997888068 peaks=9d791c64 scores=24.000000000 runs=1
capture slow status=calibrated rate=250.000000000 conf=0.745032547 timing=250.000000000 wave=66.079295154 quality=1.000000000 usable=23.000000000 beats=25 hr=65.990818669 peaks=49fec375 scores=23.000000000 runs=2
capture badclock status=beats_disagree rate=nil conf=0.000000000 timing=400.000000000 wave=52.747252747 quality=1.000000000 usable=30.000000000 beats=-1 hr=nil peaks=811c9dc5 scores=24.000000000 runs=1
capture startup status=calibrated rate=500.000000000 conf=0.995004995 timing=500.000000000 wave=65.934065934 quality=0.916666667 usable=21.500000000 beats=24 hr=67.678424938 peaks=6e07a8a9 scores=22.000000000 runs=1
capture noref status=no_reference rate=nil conf=0.000000000 timing=500.000000000 wave=nil quality=1.000000000 usable=24.000000000 beats=-1 hr=nil peaks=811c9dc5 scores=24.000000000 runs=1
capture refs status=references_disagree rate=nil conf=0.000000000 timing=500.000000000 wave=nil quality=1.000000000 usable=24.000000000 beats=-1 hr=nil peaks=811c9dc5 scores=24.000000000 runs=1
"""
}
