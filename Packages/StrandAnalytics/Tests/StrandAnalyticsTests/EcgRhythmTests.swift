import XCTest
import WhoopProtocol
@testable import WhoopStore
@testable import StrandAnalytics

/// Interval series built from + - * only, shared with the Kotlin `EcgRhythmClassifierTest`.
enum RhythmSeries {
    static func regular(_ n: Int, _ seed: UInt64) -> [Double] {
        var s = seed
        return (0..<n).map { _ in 850.0 + Double(EcgTestSignals.lcg(&s) % 31 - 15) }
    }
    static func irregular(_ n: Int, _ seed: UInt64) -> [Double] {
        var s = seed
        return (0..<n).map { _ in 450.0 + Double(EcgTestSignals.lcg(&s) % 600) }
    }
    static func ectopy(_ n: Int, every: Int) -> [Double] {
        var out = regular(n, 3)
        var i = 4
        while i + 1 < n {
            out[i] = 520
            out[i + 1] = 1150
            i += every
        }
        return out
    }
    static func bigeminy(_ n: Int) -> [Double] { (0..<n).map { $0 % 2 == 0 ? 620.0 : 1080.0 } }
    /// A premature beat, its pause and one normal beat, repeated.
    static func trigeminy(_ n: Int) -> [Double] { (0..<n).map { [620.0, 1080, 850][$0 % 3] } }
    /// Two premature beats in a row, then the pause.
    static func couplets(_ n: Int, every: Int) -> [Double] {
        var out = regular(n, 3)
        var i = 4
        while i + 2 < n {
            out[i] = 520
            out[i + 1] = 520
            out[i + 2] = 1200
            i += every
        }
        return out
    }
}

final class EcgRhythmClassifierTests: XCTestCase {
    private func classify(_ stretches: [[Double]], usable: Double = 60, calibrated: Bool = true,
                          pWave: Double? = nil) -> EcgRhythmResult {
        EcgRhythmClassifier.classify(stretches: stretches, usableSeconds: usable, calibrated: calibrated,
                                     pWaveScore: pWave)
    }

    /// Printed by the classifier compiled on its own with swiftc; the Kotlin test holds the same literals.
    func testParityOracle() {
        let cases: [([[Double]], EcgRhythmClass, EcgRhythmReason, Double, [Double])] = [
            ([RhythmSeries.regular(60, 7)], .sinus, .none, 0.99998049954966539,
             [60, 850.64999999999998, 0.013767371286735938, -2.6516562009060465, 0.62068965517241381,
              1.1054561474810769, 0, 0.83914942744656063, 0]),
            ([RhythmSeries.irregular(70, 11)], .possibleAfib, .none, 0.98173391074401406,
             [57, 827.87719298245611, 0.2951023359244459, -0.62019935229724243, 0.71111111111111114,
              1.2386909406294817, 0.8448545856737355, 1.0188603150192537, 0.18571428571428572]),
            ([RhythmSeries.ectopy(66, every: 7)], .inconclusive, .ectopy, 0,
             [48, 848.66666666666663, 0.013790544817656764, -2.6493219282271419, 0.5357142857142857,
              1.026574992008948, 0.055384599250020393, 1.0526537121783379, 0.27272727272727271]),
            ([RhythmSeries.bigeminy(60)], .inconclusive, .ectopy, 0,
             [56, 866.42857142857144, 0.5309150865622424, -2.6700351101007369, 1, 0, 0.31537738182592157, 0,
              0.066666666666666666]),
            ([RhythmSeries.irregular(14, 5), [3000, 200], RhythmSeries.irregular(40, 9),
              RhythmSeries.regular(25, 2)], .sinus, .none, 0.90644528590331896,
             [69, 812.8115942028985, 0.21837211681748847, -2.2727159117637781, 0.69090909090909092,
              0.93283195388526507, 0.76248448217754761, 0.89366323908632739, 0.12658227848101267]),
        ]
        for (stretches, rhythm, reason, confidence, values) in cases {
            let result = classify(stretches)
            XCTAssertEqual(result.rhythm, rhythm)
            XCTAssertEqual(result.reason, reason)
            XCTAssertEqual(result.confidence, confidence)
            let f = result.features!
            XCTAssertEqual([Double(f.beats), f.meanRrMs] + f.vector, values)
        }
        XCTAssertEqual([0.001, 0.5, 1, 2, 10, 853.7].map(EcgRhythmClassifier.logarithm),
                       [-6.9077552789821368, -0.69314718055994529, 0, 0.69314718055994529,
                        2.3025850929940455, 6.7495798440162611])
        XCTAssertEqual([-50, -3.3, 0, 0.7, 5, 50].map(EcgRhythmClassifier.exponential),
                       [4.248354255291595e-18, 0.036883167401240015, 1, 2.0137527074704771,
                        148.41315910257663, 2.3538526683701962e+17])
    }

    func testIrregularAcrossSeedsAndRegularAcrossRates() {
        for seed: UInt64 in 1...20 {
            XCTAssertEqual(classify([RhythmSeries.irregular(70, seed)]).rhythm, .possibleAfib, "seed \(seed)")
            XCTAssertEqual(classify([RhythmSeries.regular(60, seed)]).rhythm, .sinus, "seed \(seed)")
        }
        for scale in [0.6, 0.8, 1.2, 1.5] {
            XCTAssertEqual(classify([RhythmSeries.regular(60, 4).map { $0 * scale }]).rhythm, .sinus)
        }
    }

    func testFrequentPrematureBeatsAreNeverCalledAfib() {
        for every in 5...20 {
            XCTAssertNotEqual(classify([RhythmSeries.ectopy(70, every: every)]).rhythm, .possibleAfib, "\(every)")
        }
    }

    func testTrigeminyAndCoupletsAreNeverCalledAfib() {
        XCTAssertNotEqual(classify([RhythmSeries.trigeminy(60)]).rhythm, .possibleAfib)
        for every in 5...20 {
            XCTAssertNotEqual(classify([RhythmSeries.couplets(70, every: every)]).rhythm, .possibleAfib, "\(every)")
        }
    }

    func testGates() {
        let series = [RhythmSeries.irregular(70, 11)]
        XCTAssertEqual(classify(series, calibrated: false).reason, .uncalibrated)
        XCTAssertEqual(classify(series, usable: 29.9).reason, .tooShort)
        XCTAssertEqual(classify(series, usable: 30).rhythm, .possibleAfib)
        XCTAssertEqual(classify([]).reason, .tooFewBeats)
        XCTAssertEqual(classify([RhythmSeries.regular(10, 1)]).reason, .tooFewBeats)
        XCTAssertEqual(classify([RhythmSeries.regular(40, 1) + [Double](repeating: 100, count: 10)]).reason, .noisy)
        XCTAssertEqual(classify([RhythmSeries.regular(80, 1).map { $0 * 0.4 }]).reason, .heartRate)
        for result in [classify(series, calibrated: false), classify(series, usable: 1)] {
            XCTAssertEqual(result.rhythm, .unreadable)
            XCTAssertEqual(result.confidence, 0)
        }
    }

    /// The class follows the probability against the two thresholds, and an alert needs more than a call.
    func testThresholds() {
        XCTAssertGreaterThan(EcgRhythmClassifier.alertThreshold, EcgRhythmClassifier.afibThreshold)
        XCTAssertGreaterThan(EcgRhythmClassifier.afibThreshold, EcgRhythmClassifier.sinusThreshold)
        var between = 0
        for share in 0...60 {
            let series = [RhythmSeries.irregular(share, 3) + RhythmSeries.regular(70 - share, 3)]
            let result = classify(series)
            guard let f = result.features, f.ectopicFraction <= EcgRhythmClassifier.maxEctopicFraction else { continue }
            let p = EcgRhythmClassifier.probability(f)
            if p >= EcgRhythmClassifier.afibThreshold {
                XCTAssertEqual(result.rhythm, .possibleAfib)
                XCTAssertEqual(result.confidence, p)
            } else if p <= EcgRhythmClassifier.sinusThreshold {
                XCTAssertEqual(result.rhythm, .sinus)
                XCTAssertEqual(result.confidence, 1 - p)
            } else {
                between += 1
                XCTAssertEqual(result.reason, .uncertain)
            }
        }
        XCTAssertGreaterThan(between, 0)
    }

    func testPWavesOnlyHoldBackAnAfibCall() {
        let afib = [RhythmSeries.irregular(70, 11)]
        XCTAssertEqual(classify(afib, pWave: 0.9).reason, .pWavesSeen)
        XCTAssertEqual(classify(afib, pWave: 0.1).rhythm, .possibleAfib)
        XCTAssertEqual(classify([RhythmSeries.regular(60, 7)], pWave: 0).rhythm, .sinus)
        XCTAssertEqual(classify(afib).modelVersion, "rr-1")
        XCTAssertEqual(classify(afib, pWave: 0.1).modelVersion, "rr-1+p")
    }
}

final class EcgRhythmWaveformTests: XCTestCase {
    private let calibration = EcgRateCalibration(status: .calibrated, rateHz: 500, confidence: 1, timingRateHz: 500,
                                                 waveformHr: nil, strapHr: nil, rrHr: nil)

    /// A QRS and T wave at each beat, and with `pWave` a P wave before it, the beats `intervalsMs` apart,
    /// sampled at 500 Hz.
    static func waveform(_ intervalsMs: [Double], seconds: Int, pWave: Bool = false) -> [Int32] {
        var out = [Double](repeating: 0, count: seconds * 500)
        func bump(_ centre: Double, _ half: Double, _ height: Double) {
            let lo = max(0, Int((centre - half) * 500))
            let hi = min(out.count, Int((centre + half) * 500) + 1)
            for i in lo..<max(lo, hi) {
                let d = (Double(i) / 500 - centre) / half
                if d > -1 && d < 1 { out[i] += height * (1 - d * d) }
            }
        }
        var at = 0.5
        for interval in intervalsMs where at < Double(seconds) - 0.5 {
            if pWave { bump(at - 0.17, 0.05, 150) }
            bump(at - 0.035, 0.015, -150)
            bump(at, 0.025, 1200)
            bump(at + 0.035, 0.015, -250)
            bump(at + 0.25, 0.08, 250)
            at += interval / 1000
        }
        var state: UInt64 = 7
        return out.map { Int32($0) + Int32(EcgTestSignals.lcg(&state) % 41 - 20) }
    }

    func testAnUnusableRecordSplitsTheRrStretches() {
        let signal = EcgTestSignals.ecg(bpm: 66, rate: 500, seconds: 30).samples
        var records = EcgTestSignals.records(signal, rate: 500, perRecord: 500)
        let lifted = EcgTestSignals.records(signal, rate: 500, perRecord: 500, contact: false)
        XCTAssertEqual(EcgCaptureAnalysis.analyze(records: records, calibration: calibration).rrStretches.count, 1)
        records.replaceSubrange(14..<16, with: lifted[14..<16])
        XCTAssertEqual(EcgCaptureAnalysis.analyze(records: records, calibration: calibration).rrStretches.count, 2)
    }

    func testAnIrregularWaveformReachesPossibleAfib() {
        let signal = Self.waveform(RhythmSeries.irregular(90, 11), seconds: 60)
        let analysis = EcgCaptureAnalysis.analyze(
            records: EcgTestSignals.records(signal, rate: 500, perRecord: 500), calibration: calibration)
        let result = EcgRhythmClassifier.classify(stretches: analysis.rrStretches,
                                                  usableSeconds: analysis.usableSeconds,
                                                  calibrated: analysis.calibration.isCalibrated)
        XCTAssertEqual(result.rhythm, .possibleAfib)
    }

    /// The veto against the app's own P-wave scorer, not a hand-picked score.
    func testThePWaveScorerHoldsBackOnlyAnIrregularReadingWithPWaves() throws {
        func read(_ intervals: [Double], pWave: Bool) throws -> (score: Double, result: EcgRhythmResult) {
            let signal = Self.waveform(intervals, seconds: 60, pWave: pWave)
            let analysis = EcgCaptureAnalysis.analyze(
                records: EcgTestSignals.records(signal, rate: 500, perRecord: 500), calibration: calibration)
            let score = try XCTUnwrap(EcgBeatMetrics.morphology(analysis)?.pWaveScore)
            return (score, EcgRhythmClassifier.classify(stretches: analysis.rrStretches,
                                                        usableSeconds: analysis.usableSeconds, calibrated: true,
                                                        pWaveScore: score))
        }
        let sinus = try read(RhythmSeries.regular(90, 7), pWave: true)
        XCTAssertGreaterThanOrEqual(sinus.score, EcgRhythmClassifier.pWaveVeto)
        XCTAssertEqual(sinus.result.rhythm, .sinus)

        let afib = try read(RhythmSeries.irregular(90, 11), pWave: false)
        XCTAssertLessThan(afib.score, EcgMorphologyAnalyzer.minPWaveScoreForPr)
        XCTAssertEqual(afib.result.rhythm, .possibleAfib)

        let withWaves = try read(RhythmSeries.irregular(90, 11), pWave: true)
        XCTAssertGreaterThanOrEqual(withWaves.score, EcgRhythmClassifier.pWaveVeto)
        XCTAssertEqual(withWaves.result.rhythm, .inconclusive)
        XCTAssertEqual(withWaves.result.reason, .pWavesSeen)
    }
}

final class EcgRhythmPassTests: XCTestCase {
    private let device = "my-whoop"
    private let base = 1_760_000_000

    private func inner(index: Int, samples: [Int32], hr: UInt8) -> [UInt8] {
        var b = [UInt8](repeating: 0, count: Whoop5Ecg.r16InnerLength)
        b[0] = 47
        b[1] = 16
        func put(_ value: UInt32, at: Int, bytes: Int) {
            for i in 0..<bytes { b[at + i] = UInt8((value >> (8 * UInt32(i))) & 0xFF) }
        }
        put(UInt32(1000 + index), at: 3, bytes: 4)
        put(UInt32(base + index), at: 7, bytes: 4)
        b[13] = 3
        b[14] = 0x08
        b[19] = hr
        put(UInt32(samples.count), at: 24, bytes: 2)
        for (i, s) in samples.enumerated() {
            let raw = Int(s) & 0x3FFFF
            let o = 26 + i * 3
            b[o] = UInt8(raw >> 16)
            b[o + 1] = UInt8((raw >> 8) & 0xFF)
            b[o + 2] = UInt8(raw & 0xFF)
        }
        return b
    }

    private func bank(_ store: WhoopStore, records: Range<Int>, signal: [Int32]? = nil,
                      hr: UInt8 = 66) async throws {
        let signal = signal ?? EcgTestSignals.ecg(bpm: 66, rate: 500, seconds: 60).samples
        let rows = records.map { i in
            EcgWaveformSample(ts: base + i, sequence: 1000 + i,
                              record: inner(index: i, samples: Array(signal[(i * 500)..<((i + 1) * 500)]), hr: hr))
        }
        _ = try await store.insert(Streams(ecgWaveform: rows), deviceId: device)
    }

    private func only(_ store: WhoopStore) async throws -> EcgCaptureRow {
        let rows = try await store.ecgCaptures(deviceId: device)
        XCTAssertEqual(rows.count, 1)
        return rows[0]
    }

    func testNothingIsClassifiedWithoutConsent() async throws {
        let store = try await WhoopStore.inMemory()
        try await bank(store, records: 0..<45)
        try await EcgCaptureAnalyzer.refresh(store: store, deviceId: device, now: base + 100)
        let row = try await only(store)
        XCTAssertNil(row.rhythmClass)
        XCTAssertNil(row.rhythmModelVersion)
    }

    /// The capture pass stores the P-wave score with the row, and the rhythm pass reads it from there.
    func testTheStoredPWaveScoreReachesTheResult() async throws {
        let store = try await WhoopStore.inMemory()
        let intervals = RhythmSeries.irregular(90, 11)
        let mean = intervals.prefix(70).reduce(0, +) / 70
        try await bank(store, records: 0..<60, signal: EcgRhythmWaveformTests.waveform(intervals, seconds: 60),
                       hr: UInt8(60_000 / mean))
        try await EcgCaptureAnalyzer.refreshWithRhythm(store: store, deviceId: device, now: base + 100)
        let row = try await only(store)
        XCTAssertLessThan(try XCTUnwrap(row.pWaveScore), EcgRhythmClassifier.pWaveVeto)
        XCTAssertEqual(row.rhythmModelVersion, "rr-1+p")
        XCTAssertEqual(row.rhythmClass, "possibleAfib")
    }

    func testWritesOnceAndClearsOnABasisChange() async throws {
        let store = try await WhoopStore.inMemory()
        try await bank(store, records: 0..<20)
        try await EcgCaptureAnalyzer.refreshWithRhythm(store: store, deviceId: device, now: base + 100)
        let short = try await only(store)
        XCTAssertEqual(short.rhythmClass, "unreadable")

        try await bank(store, records: 20..<45)
        try await EcgCaptureAnalyzer.refresh(store: store, deviceId: device, now: base + 100)
        let grown = try await only(store)
        XCTAssertNil(grown.rhythmClass)

        let first = try await EcgRhythmPass.run(store: store, deviceId: device)
        let again = try await EcgRhythmPass.run(store: store, deviceId: device)
        XCTAssertEqual([first, again], [1, 0])
        let scored = try await only(store)
        XCTAssertEqual(scored.rhythmClass, "sinus")
        XCTAssertNotNil(scored.pWaveScore)
        XCTAssertEqual(scored.rhythmModelVersion, "rr-1+p")

        // A result computed from an outdated row is not written.
        let stale = try await store.saveEcgRhythm(basis: short, rhythmClass: "possibleAfib", confidence: 1,
                                                  modelVersion: "rr-1")
        XCTAssertFalse(stale)

        let claimed = try await store.claimEcgRhythmAlert(deviceId: device, startTs: base, at: 5)
        let twice = try await store.claimEcgRhythmAlert(deviceId: device, startTs: base, at: 9)
        XCTAssertEqual([claimed, twice], [true, false])
        try await bank(store, records: 45..<60)
        try await EcgCaptureAnalyzer.refresh(store: store, deviceId: device, now: base + 100)
        let changed = try await only(store)
        XCTAssertNil(changed.rhythmClass)
        XCTAssertNil(changed.rhythmConfidence)
        XCTAssertEqual(changed.rhythmAlertedAt, 5)
    }

    func testAlertCandidates() {
        func row(_ start: Int, _ rhythm: String, _ confidence: Double, alerted: Int? = nil) -> EcgCaptureRow {
            var r = EcgCaptureRow(deviceId: device, startTs: start, endTs: start + 60, recordCount: 61,
                                  sampleCount: 30_500, sampleRateHz: 500, rateConfidence: 1,
                                  rateStatus: "calibrated", quality: 1, usableSeconds: 60, beatCount: 70,
                                  meanHr: 70, analysisVersion: 1)
            r.rhythmClass = rhythm
            r.rhythmConfidence = confidence
            r.rhythmAlertedAt = alerted
            return r
        }
        let now = 10_000_000
        let week = EcgRhythmPass.alertMaxAgeSeconds
        let rows = [
            row(now - 100, "possibleAfib", 0.95),
            row(now - 200, "possibleAfib", EcgRhythmClassifier.alertThreshold),
            row(now - 300, "possibleAfib", 0.89),
            row(now - 400, "sinus", 0.99),
            row(now - 500, "possibleAfib", 0.99, alerted: 1),
            row(now - week - 100, "possibleAfib", 0.99),
        ]
        XCTAssertEqual(EcgRhythmPass.alertCandidates(rows, now: now).map(\.startTs), [now - 200, now - 100])
    }
}
