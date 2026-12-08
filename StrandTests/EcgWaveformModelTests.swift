import XCTest
import StrandAnalytics
@testable import Strand

final class EcgWaveformModelTests: XCTestCase {
    private func model(_ samples: [Int32], rate: Double? = nil) -> EcgWaveformModel {
        let calibration = EcgRateCalibration(status: rate == nil ? .noReference : .calibrated, rateHz: rate,
                                             confidence: 0, timingRateHz: rate, waveformHr: nil,
                                             strapHr: nil, rrHr: nil)
        return EcgWaveformModel(analysis: EcgCaptureAnalysis(calibration: calibration, samples: samples,
                                                             spans: [], peaks: [], rrMs: [], quality: 1,
                                                             usableSeconds: 0, beatCount: nil, meanHr: nil))
    }

    func testDecimationKeepsASpike() {
        var samples = [Int32](repeating: 0, count: 15_000)
        samples[7_321] = 9_000
        samples[7_322] = -9_000
        let columns = model(samples).columns(start: 0, visible: 15_000, width: 300)
        XCTAssertLessThanOrEqual(columns.count, 300)
        XCTAssertEqual(columns.map(\.high).max(), 9_000)
        XCTAssertEqual(columns.map(\.low).min(), -9_000)
    }

    func testZoomedOutKeepsASpikeAtTheLastSample() {
        var samples = [Int32](repeating: 0, count: 15_001)
        samples[15_000] = 9_000
        let columns = model(samples).columns(start: 0, visible: 15_001, width: 300)
        XCTAssertEqual(columns.last?.high, 9_000)
    }

    func testScaleFollowsUsableRecordsOnly() {
        let samples: [Int32] = [-126_976, 126_976, -40, 60]
        let spans = [
            EcgCaptureAnalysis.Span(start: 0, count: 2, quality: EcgRecordQuality(score: 0, issues: []),
                                    startsRun: true),
            EcgCaptureAnalysis.Span(start: 2, count: 2, quality: EcgRecordQuality(score: 1, issues: []),
                                    startsRun: false),
        ]
        let calibration = EcgRateCalibration(status: .noReference, rateHz: nil, confidence: 0, timingRateHz: nil,
                                             waveformHr: nil, strapHr: nil, rrHr: nil)
        let m = EcgWaveformModel(analysis: EcgCaptureAnalysis(
            calibration: calibration, samples: samples, spans: spans, peaks: [], rrMs: [], quality: 0.5,
            usableSeconds: 0, beatCount: nil, meanHr: nil))
        XCTAssertEqual(m.low, -40)
        XCTAssertEqual(m.high, 60)
    }

    func testZoomedInReturnsOneColumnPerSample() {
        let columns = model((0..<100).map { Int32($0) }).columns(start: 10, visible: 50, width: 400)
        XCTAssertEqual(columns.count, 50)
        XCTAssertEqual(columns.first?.low, 10)
        XCTAssertEqual(columns.last?.high, 59)
    }

    func testClampStaysInsideTheCapture() {
        let m = model([Int32](repeating: 0, count: 1_000))
        XCTAssertEqual(m.clamp(start: 900, visible: 500).start, 500)
        XCTAssertEqual(m.clamp(start: -5, visible: 5_000).visible, 1_000)
        XCTAssertEqual(m.clamp(start: 0, visible: 1).visible, EcgWaveformModel.minVisible)
    }

    func testGridStepIsRoundInSecondsOrSamples() {
        XCTAssertEqual(model([0], rate: 500).gridStep(visible: 2_500), 500)
        XCTAssertEqual(model([0]).gridStep(visible: 600), 100)
    }
}
