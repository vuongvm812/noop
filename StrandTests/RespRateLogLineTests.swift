import XCTest
import StrandAnalytics
@testable import Strand

/// Pins the per-day resp diagnostic (#1331). Kotlin twin: `RespRateLogLineTest`.
///
/// CHANGED EXPECTATIONS: the line used to be `rpm=` alone for a value, and to infer a cause from the
/// main night's beat-accuracy for a nil. The estimator now reports what it did itself (method, source,
/// windows, quality, banked ranges), so the inferred "gate refused / cause is elsewhere" text is gone.
final class RespRateLogLineTests: XCTestCase {

    private func line(_ e: RespRateEstimator.Estimate?, beatAccurate: Double? = nil,
                      rrIntegrity: String? = nil) -> String {
        IntelligenceEngine.respRateLogLine(day: "2026-08-26", estimate: e, beatAccurate: beatAccurate,
                                           rrIntegrity: rrIntegrity)
    }

    func testARateCarriesMethodSourceWindowsAndQuality() {
        let e = RespRateEstimator.Estimate(rateBpm: 14.26, source: .sleep, windowsAccepted: 40,
                                           windowsRejected: 15, quality: 0.714)
        XCTAssertEqual(line(e, beatAccurate: 0.9, rrIntegrity: "plausible"),
                       "resp day=2026-08-26 rpm=14.3 method=lomb-scargle source=sleep windows=40/55 quality=0.71")
    }

    func testTiesRoundHalfUp() {
        for (rate, shown) in [(14.25, "14.3"), (14.35, "14.4"), (12.45, "12.5")] {
            let e = RespRateEstimator.Estimate(rateBpm: rate, source: .sleep, windowsAccepted: 1, quality: 0.125)
            XCTAssertEqual(line(e),
                           "resp day=2026-08-26 rpm=\(shown) method=lomb-scargle source=sleep windows=1/1 quality=0.13")
        }
    }

    func testAQuietNilCarriesTheMeasurements() {
        let e = RespRateEstimator.Estimate(rateBpm: nil, source: .quiet, windowsRejected: 3, bankedRanges: 1)
        XCTAssertEqual(line(e, beatAccurate: 0.45, rrIntegrity: "crossSecondOverCount"),
                       "resp day=2026-08-26 rpm=nil method=lomb-scargle source=quiet windows=0/3 quality=nil"
                       + " bankedRanges=1 nightBeatAccurate=0.45 rrIntegrity=crossSecondOverCount")
    }

    func testNaNFractionAndUnknownIntegrity() {
        let e = RespRateEstimator.Estimate(rateBpm: nil, source: .sleep)
        XCTAssertEqual(line(e, beatAccurate: Double.nan),
                       "resp day=2026-08-26 rpm=nil method=lomb-scargle source=sleep windows=0/0 quality=nil"
                       + " nightBeatAccurate=NaN rrIntegrity=unknown")
    }

    func testVendorAndMissingEstimate() {
        XCTAssertEqual(line(RespRateEstimator.Estimate(rateBpm: 17, source: .vendor)),
                       "resp day=2026-08-26 rpm=17.0 method=vendor source=sleep")
        XCTAssertEqual(line(nil), "resp day=2026-08-26 rpm=nil")
    }
}
