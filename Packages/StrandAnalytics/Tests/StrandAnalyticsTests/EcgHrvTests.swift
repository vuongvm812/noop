import XCTest
import WhoopProtocol
@testable import StrandAnalytics

final class EcgHrvTests: XCTestCase {

    private func f(_ x: Double) -> String { String(format: "%.9f", x) }

    private func line(_ name: String, _ outcome: EcgHrv.Outcome) -> String {
        switch outcome {
        case .refused(let r): return "\(name) refused=\(r.rawValue)"
        case .reading(let r):
            return "\(name) rmssd=\(f(r.rmssd)) sdnn=\(f(r.sdnn)) hr=\(f(r.meanHr)) beats=\(r.beats) usable=\(f(r.usableSeconds))"
        }
    }

    /// Jittered intervals with an ectopic every `ectopic` and a stretch break every `stretch`.
    private func series(_ n: Int, jitter: Int, ectopic: Int, stretch: Int, seed: UInt64) -> ([Double], [Bool]) {
        var state = seed
        var rr = [Double]()
        var follows = [Bool]()
        for i in 0..<n {
            var v = Double(800 + EcgTestSignals.lcg(&state) % (2 * jitter + 1) - jitter)
            if ectopic > 0 && i % ectopic == ectopic - 1 { v *= 0.5 }
            // A level step at each break, so a difference taken across it would show.
            if stretch > 0 && (i / stretch) % 2 == 1 { v += 90 }
            rr.append(v)
            follows.append(i > 0 && !(stretch > 0 && i % stretch == 0))
        }
        return (rr, follows)
    }

    private func report() -> String {
        var out = [String]()
        for (name, n, jitter, ectopic, stretch, usable) in
            [("steady", 70, 30, 0, 0, 60.0), ("ectopic", 70, 30, 9, 0, 60.0), ("stretches", 70, 30, 0, 12, 60.0),
             ("few", 19, 30, 0, 0, 60.0), ("short", 70, 30, 0, 0, 29.9)] {
            let (rr, follows) = series(n, jitter: jitter, ectopic: ectopic, stretch: stretch, seed: 11)
            out.append(line(name, EcgHrv.fromIntervals(rrMs: rr, follows: follows, usableSeconds: usable)))
        }
        // Most intervals out of range, with enough left to pass the beat floor.
        let (rr, follows) = series(70, jitter: 30, ectopic: 0, stretch: 0, seed: 11)
        let noisy = rr.enumerated().map { $0.offset < 40 ? 100 : $0.element }
        out.append(line("noisy", EcgHrv.fromIntervals(rrMs: noisy, follows: follows, usableSeconds: 60)))
        for (name, strapHr) in [("capture", 66), ("uncalibrated", 0)] {
            let signal = EcgTestSignals.ecg(bpm: 66, rate: 500, seconds: 70, noise: 120)
            var records = EcgTestSignals.records(signal.samples, rate: 500, perRecord: 500, averageHR: UInt8(strapHr))
            for i in [30, 31] {
                let r = records[i]
                records[i] = EcgRecord(kind: r.kind, sequence: r.sequence, strapSeconds: r.strapSeconds,
                                       subseconds: r.subseconds, samples: r.samples, sampleFlags: r.sampleFlags,
                                       qualityRaw: 3, contact: false, unreadableRaw: 0, averageHR: r.averageHR,
                                       liveHR: 0)
            }
            let analysis = EcgCaptureAnalysis.analyze(records: records, referenceRrMs: [])
            out.append("\(name) rr=\(analysis.rrMs.count) breaks=\(analysis.rrFollows.filter { !$0 }.count)")
            out.append(line(name, EcgHrv.compute(analysis)))
        }
        return out.joined(separator: "\n")
    }

    func testMatchesTheSharedOracle() {
        let actual = report()
        if actual != Self.expected { print("ORACLE-BEGIN\n\(actual)\nORACLE-END") }
        XCTAssertEqual(actual, Self.expected)
    }

    func testNoDifferenceIsTakenAcrossABreak() {
        // Two flat stretches at different levels: any non-zero RMSSD would come from the break.
        let rr = [Double](repeating: 800, count: 25) + [Double](repeating: 900, count: 25)
        let follows = rr.indices.map { $0 != 0 && $0 != 25 }
        guard case .reading(let reading) = EcgHrv.fromIntervals(rrMs: rr, follows: follows, usableSeconds: 60) else {
            return XCTFail("refused")
        }
        XCTAssertEqual(reading.rmssd, 0)
        XCTAssertEqual(reading.beats, 50)
    }

    func testClaspCaveatSaysItIsNotOvernightHrv() {
        let caveat = SpotHrvReading.caveatFor(.ecgClasp)
        XCTAssertTrue(caveat.hasPrefix("From the ECG clasp."))
        XCTAssertTrue(caveat.contains("60 s spot reading, not comparable to overnight HRV"))
    }

    private static let expected = """
steady rmssd=24.579064970 sdnn=16.766333466 hr=74.982593327 beats=70 usable=60.000000000
ectopic rmssd=25.202813696 sdnn=16.164334638 hr=74.893009986 beats=63 usable=60.000000000
stretches rmssd=25.009373243 sdnn=49.051038193 hr=71.098471383 beats=70 usable=60.000000000
few refused=too_few_beats
short refused=too_little_signal
noisy refused=too_noisy
capture rr=73 breaks=2
capture rmssd=2.027973386 sdnn=1.203748584 hr=65.999638358 beats=73 usable=68.000000000
uncalibrated rr=0 breaks=0
uncalibrated refused=uncalibrated
"""
}
