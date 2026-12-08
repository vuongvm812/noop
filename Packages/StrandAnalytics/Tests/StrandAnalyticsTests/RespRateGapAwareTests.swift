import XCTest
@testable import StrandAnalytics
import WhoopProtocol   // RRInterval

/// #977 — the RSA respiratory-rate path must not splice across dropped beats.
///
/// The estimator rebuilds beat times by cumulatively summing RR, which cannot represent a stretch
/// where no beats arrived: a 30–45 s dropout is stitched shut and the two sides become adjacent on the
/// beat-time axis, so the series gets a discontinuity that is not physiology. The reporter
/// measured Σ(rrMs) ÷ wall-clock of 0.859 on one WHOOP 5 corpus — one wearer, one strap, so an existence
/// proof that dropouts reach this magnitude, not a population figure.
///
/// The signal is `ts`, and only `ts`: these beats were lost before storage, so they were never in the
/// array to be marked, and `cleanRRGapAware` — which takes `[Double]` and has no clock — cannot see them.
///
/// Every vector here is synthetic and says so. Inventing a "real capture" for a timing bug would be
/// worse than useless: the property under test is the relationship between `ts` and Σ RR, which a
/// fabricated capture would assert by construction.
final class RespRateGapAwareTests: XCTestCase {

    /// ~15 breaths/min of RSA on ~900 ms beats, with `ts` advancing consistently with the intervals.
    /// `gapAfter` inserts a wall-clock jump of `gapS` after that beat index WITHOUT adding beats —
    /// exactly what a dropout looks like in the store.
    private func series(beats: Int, gapAfter: Int? = nil, gapS: Int = 40) -> [RRInterval] {
        var rows: [RRInterval] = []
        var t = 1_000_000
        var carryMs = 0.0
        for i in 0..<beats {
            let rr = 900.0 + 60.0 * sin(2.0 * Double.pi * Double(i) * 0.9 / 4.0)
            carryMs += rr
            if let g = gapAfter, i == g { t += gapS }
            rows.append(RRInterval(ts: t, rrMs: Int(rr.rounded())))
            if carryMs >= 1000 { t += Int(carryMs / 1000); carryMs -= Double(Int(carryMs / 1000)) * 1000 }
        }
        return rows
    }

    /// A contiguous series recovers the injected 15 breaths/min.
    func testContiguousNightStillProducesARate() {
        let rate = respRateFromRR(series(beats: 330), start: 0, end: 2_000_000)
        XCTAssertEqual(rate, 15.0, accuracy: 0.5)
    }

    /// CHANGED EXPECTATION: this used to require NaN, because the peak picker could only skip the whole
    /// 5-minute window holding a splice. The spectral estimator cuts the series at the hole and fits
    /// each side on its own, so the same input now yields the true rate rather than nothing — the hole
    /// is still never stitched.
    func testASpliceCutsTheSeriesInsteadOfDiscardingTheWindow() {
        let clean = series(beats: 330)
        let spliced = series(beats: 330, gapAfter: 165)
        XCTAssertEqual(clean.map(\.rrMs), spliced.map(\.rrMs), "the fixture must differ only in ts")
        XCTAssertEqual(respRateFromRR(spliced, start: 0, end: 2_000_000), 15.0, accuracy: 0.5)
    }

    /// A one-second discrepancy is `ts` quantisation, not a dropout: `ts` is whole seconds while beats
    /// are sub-second, so a strict "any disagreement is a gap" rule would reject every ordinary night.
    func testSecondLevelJitterIsNotTreatedAsAGap() {
        let jittered = series(beats: 330, gapAfter: 165, gapS: 1)
        XCTAssertEqual(respRateFromRR(jittered, start: 0, end: 2_000_000), 15.0, accuracy: 0.5)
    }

    /// The row filter must keep exactly what `HRVAnalyzer.rangeFilter` keeps — the fix filters rows
    /// rather than values to retain `ts`, and that equivalence is the reason it is safe.
    func testRowFilterMatchesRangeFilter() {
        let raw: [Double] = [250, 300, 900, 1500, 2000, 2001, 45]
        let viaRange = HRVAnalyzer.rangeFilter(raw)
        let viaRows = raw.filter { $0 >= HRVAnalyzer.rrMinMs && $0 <= HRVAnalyzer.rrMaxMs }
        XCTAssertEqual(viaRange, viaRows)
    }
}
