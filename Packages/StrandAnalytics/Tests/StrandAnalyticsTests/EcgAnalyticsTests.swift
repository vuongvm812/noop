import XCTest
import WhoopProtocol
@testable import StrandAnalytics

final class EcgAnalyticsTests: XCTestCase {

    private func score(_ truth: [Int], _ found: [Int], rate: Double, skip: Double = 0.4)
        -> (se: Double, ppv: Double) {
        let tolerance = Int(0.1 * rate)
        let from = Int(skip * rate)
        let t = truth.filter { $0 >= from }
        let f = found.filter { $0 >= from - tolerance }
        let hit = t.filter { x in f.contains { abs($0 - x) <= tolerance } }.count
        let good = f.filter { x in truth.contains { abs($0 - x) <= tolerance } }.count
        return (Double(hit) / Double(max(1, t.count)), Double(good) / Double(max(1, f.count)))
    }

    // MARK: Detector

    func testDetectorRecoversManyHeartRatesWithNoiseAndWander() {
        for rate in [100.0, 250.0, 500.0] {
            for bpm in [40.0, 55, 70, 90, 120, 150, 180] {
                let signal = EcgTestSignals.ecg(bpm: bpm, rate: rate, seconds: 30)
                let beats = EcgBeatDetector.detect(samples: signal.samples.map { Double($0) }, rateHz: rate)
                let s = score(signal.peaks, beats.peaks, rate: rate)
                XCTAssertGreaterThanOrEqual(s.se, 0.97, "Se at \(bpm) bpm / \(rate) Hz")
                XCTAssertGreaterThanOrEqual(s.ppv, 0.97, "PPV at \(bpm) bpm / \(rate) Hz")
                let hr = EcgRateCalibrator.medianHr(rrMs: beats.rrMs, minimum: 3)
                XCTAssertEqual(hr ?? 0, bpm, accuracy: bpm * 0.03, "HR at \(bpm) bpm / \(rate) Hz")
                XCTAssertEqual(beats.confidences.count, beats.peaks.count)
                XCTAssertEqual(beats.rrMs.count, max(0, beats.peaks.count - 1))
            }
        }
    }

    func testDetectorHandlesInvertedPolarityAndAMissingSegment() {
        let rate = 250.0
        var signal = EcgTestSignals.ecg(bpm: 72, rate: rate, seconds: 30, polarity: -1)
        for i in Int(10 * rate)..<Int(13 * rate) { signal.samples[i] = 0 }
        let truth = signal.peaks.filter { Double($0) < 10 * rate || Double($0) > 13 * rate }
        let beats = EcgBeatDetector.detect(samples: signal.samples.map { Double($0) }, rateHz: rate)
        let s = score(truth, beats.peaks, rate: rate)
        XCTAssertGreaterThanOrEqual(s.se, 0.9)
        XCTAssertGreaterThanOrEqual(s.ppv, 0.9)
    }

    func testDetectorRefusesFlatShortOrTooSlowInput() {
        XCTAssertEqual(EcgBeatDetector.detect(samples: [Double](repeating: 0, count: 5000), rateHz: 500), .empty)
        XCTAssertEqual(EcgBeatDetector.detect(samples: [1, 2, 3], rateHz: 500), .empty)
        XCTAssertEqual(EcgBeatDetector.detect(samples: [Double](repeating: 1, count: 500), rateHz: 20), .empty)
    }

    // MARK: Calibration

    private func capture(bpm: Double = 66, rate: Double = 500, strapHr: UInt8 = 66) -> [EcgRecord] {
        let signal = EcgTestSignals.ecg(bpm: bpm, rate: rate, seconds: 30)
        return EcgTestSignals.records(signal.samples, rate: rate, perRecord: 500, averageHR: strapHr)
    }

    private func rr(_ bpm: Double, count: Int = 30) -> [Double] { [Double](repeating: 60_000 / bpm, count: count) }

    func testCalibratesWhenTimingAndBothReferencesAgree() {
        for rate in [250.0, 500.0] {
            let c = EcgRateCalibrator.calibrate(records: capture(rate: rate), referenceRrMs: rr(66))
            XCTAssertEqual(c.status, .calibrated)
            XCTAssertEqual(c.rateHz ?? 0, rate, accuracy: rate * 0.005)
            XCTAssertGreaterThan(c.confidence, 0.5)
        }
    }

    /// The strap opens a reading with two empty records and a half record, one clock second each.
    func testStartUpRecordsDoNotBiasTheRate() {
        let body = capture().map { r in
            EcgRecord(kind: r.kind, sequence: r.sequence + 3, strapSeconds: r.strapSeconds + 3,
                      subseconds: r.subseconds, samples: r.samples, sampleFlags: r.sampleFlags,
                      qualityRaw: r.qualityRaw, contact: r.contact, unreadableRaw: r.unreadableRaw,
                      averageHR: r.averageHR, liveHR: r.liveHR)
        }
        let first = body[0]
        let startUp = [0, 0, 250].enumerated().map { i, count in
            EcgRecord(kind: .r16, sequence: first.sequence - UInt32(3 - i),
                      strapSeconds: first.strapSeconds - UInt32(3 - i), subseconds: first.subseconds,
                      samples: Array(first.samples.prefix(count)),
                      sampleFlags: [UInt8](repeating: 0, count: count), qualityRaw: 0, contact: false,
                      unreadableRaw: 0, averageHR: 0, liveHR: 0)
        }
        let c = EcgRateCalibrator.calibrate(records: startUp + body, referenceRrMs: rr(66))
        XCTAssertEqual(c.status, .calibrated)
        XCTAssertEqual(c.rateHz ?? 0, 500, accuracy: 0.5)
    }

    /// Railed no-contact signal before the reading must neither produce beats nor hide the real ones.
    func testBeatsAreOnlyLookedForInUsableRecords() {
        var records = capture()
        for i in 0..<10 {
            let r = records[i]
            let railed = (0..<500).map { Int32(($0 / 37) % 2 == 0 ? 126_976 : -126_976) }
            records[i] = EcgRecord(kind: r.kind, sequence: r.sequence, strapSeconds: r.strapSeconds,
                                   subseconds: r.subseconds, samples: railed, sampleFlags: r.sampleFlags,
                                   qualityRaw: 0, contact: false, unreadableRaw: 0, averageHR: 0, liveHR: 0)
        }
        records[29] = capture()[29]
        let a = EcgCaptureAnalysis.analyze(records: records, referenceRrMs: rr(66))
        XCTAssertEqual(a.calibration.status, .calibrated)
        XCTAssertFalse(a.peaks.contains { $0 < 5000 })
        XCTAssertEqual(a.meanHr ?? 0, 66, accuracy: 2)
    }

    func testOneReferenceIsEnoughButLessConfident() {
        let both = EcgRateCalibrator.calibrate(records: capture(), referenceRrMs: rr(66))
        let one = EcgRateCalibrator.calibrate(records: capture(), referenceRrMs: [])
        XCTAssertEqual(one.status, .calibrated)
        XCTAssertLessThan(one.confidence, both.confidence)
    }

    func testRefusesWithoutAReference() {
        let c = EcgRateCalibrator.calibrate(records: capture(strapHr: 0), referenceRrMs: rr(66, count: 3))
        XCTAssertEqual(c.status, .noReference)
        XCTAssertNil(c.rateHz)
        XCTAssertEqual(c.confidence, 0)
        XCTAssertNotNil(c.timingRateHz)
    }

    func testRefusesWhenReferencesDisagreeWithEachOther() {
        let c = EcgRateCalibrator.calibrate(records: capture(strapHr: 66), referenceRrMs: rr(90))
        XCTAssertEqual(c.status, .referencesDisagree)
        XCTAssertNil(c.rateHz)
    }

    func testRefusesWhenTheRecordClockDisagreesWithHeartRate() {
        // The clock says 400 Hz; the waveform was sampled at 500.
        let signal = EcgTestSignals.ecg(bpm: 66, rate: 500, seconds: 30)
        let records = EcgTestSignals.records(signal.samples, rate: 400, perRecord: 500, averageHR: 66)
        let c = EcgRateCalibrator.calibrate(records: records, referenceRrMs: rr(66))
        XCTAssertEqual(c.status, .beatsDisagree)
        XCTAssertNil(c.rateHz)
    }

    func testRefusesTooFewRecords() {
        let c = EcgRateCalibrator.calibrate(records: Array(capture().prefix(2)), referenceRrMs: rr(66))
        XCTAssertEqual(c.status, .tooFewRecords)
    }

    func testRunsSplitOnASequenceGap() {
        var records = capture()
        records.remove(at: 10)
        XCTAssertEqual(EcgRateCalibrator.runs(records).map(\.count), [10, 19])
        XCTAssertEqual(EcgRateCalibrator.timing(records).estimate?.rateHz ?? 0, 500, accuracy: 1)
    }

    // MARK: Quality

    func testQualityFlagsContactFlatlineAndClipping() {
        let good = capture()[2]
        XCTAssertTrue(EcgQuality.score(good).isUsable)

        func record(_ samples: [Int32], contact: Bool = true, unreadable: UInt8 = 0) -> EcgRecord {
            EcgRecord(kind: .r16, sequence: 1, strapSeconds: 1, subseconds: 0, samples: samples,
                      sampleFlags: [UInt8](repeating: 0, count: samples.count), qualityRaw: 3,
                      contact: contact, unreadableRaw: unreadable, averageHR: 0, liveHR: 0)
        }
        XCTAssertEqual(EcgQuality.score(record(good.samples, contact: false)).score, 0)
        XCTAssertEqual(EcgQuality.score(record([Int32](repeating: 0, count: 500))).issues, [.flatline])
        let clipped = good.samples.map { min(max($0, -131_071), 50) }
        XCTAssertTrue(EcgQuality.score(record(clipped)).issues.contains(.clipping))
        XCTAssertFalse(EcgQuality.score(record(good.samples, unreadable: 0x02)).score >
                       EcgQuality.score(good).score)
        XCTAssertEqual(EcgQuality.score(record([])).issues, [.noSamples])
    }

    func testAnR16RecordSwingingAcrossTheConverterIsUnusable() {
        var samples = capture()[0].samples
        samples[100] = 120_000
        samples[300] = -120_000
        let r = capture()[0]
        let swung = EcgRecord(kind: .r16, sequence: r.sequence, strapSeconds: r.strapSeconds,
                              subseconds: r.subseconds, samples: samples, sampleFlags: r.sampleFlags,
                              qualityRaw: 3, contact: true, unreadableRaw: 0, averageHR: 66, liveHR: 0)
        let quality = EcgQuality.score(swung)
        XCTAssertFalse(quality.isUsable)
        XCTAssertTrue(quality.issues.contains(.artefact))
    }

    func testCoaching() {
        let on = capture()[2]
        let off = EcgTestSignals.records(on.samples, rate: 500, perRecord: 500, contact: false)[0]
        XCTAssertEqual(EcgQuality.coaching(latest: nil, hadContact: false), .waiting)
        XCTAssertEqual(EcgQuality.coaching(latest: off, hadContact: false), .holdClasp)
        XCTAssertEqual(EcgQuality.coaching(latest: off, hadContact: true), .contactLost)
        XCTAssertEqual(EcgQuality.coaching(latest: on, hadContact: true), .good)
    }

    // MARK: Whole capture

    func testAnalysisSummarisesACalibratedCaptureAndRefusesBeatsOtherwise() {
        let ok = EcgCaptureAnalysis.analyze(records: capture(), referenceRrMs: rr(66))
        XCTAssertEqual(ok.samples.count, 15_000)
        XCTAssertEqual(ok.spans.count, 30)
        XCTAssertEqual(Double(ok.beatCount ?? 0), 33, accuracy: 2)
        XCTAssertEqual(ok.meanHr ?? 0, 66, accuracy: 2)
        XCTAssertEqual(ok.usableSeconds, 30, accuracy: 2)

        let refused = EcgCaptureAnalysis.analyze(records: capture(strapHr: 0), referenceRrMs: [])
        XCTAssertNil(refused.beatCount)
        XCTAssertNil(refused.meanHr)
        XCTAssertTrue(refused.peaks.isEmpty)
        XCTAssertTrue(refused.rrMs.isEmpty)
    }

    func testLiveSnapshot() {
        XCTAssertEqual(EcgLiveSnapshot.of([]), .empty)
        let signal = EcgTestSignals.ecg(bpm: 60, rate: 100, seconds: 20)
        let live = EcgLiveSnapshot.of(EcgTestSignals.records(signal.samples, rate: 100, perRecord: 100,
                                                             kind: .r17))
        XCTAssertEqual(live.recordCount, 20)
        XCTAssertEqual(live.coaching, .good)
        XCTAssertEqual(Double(live.beatCount ?? 0), 20, accuracy: 2)
    }
}
