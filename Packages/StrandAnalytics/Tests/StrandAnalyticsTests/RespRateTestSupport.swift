@testable import StrandAnalytics
import WhoopProtocol

/// One range's rate, NaN when no window qualifies.
func respRateFromRR(_ rr: [RRInterval], start: Int, end: Int) -> Double {
    RespRateEstimator.estimate(rr: rr, ranges: [(start: start, end: end)], source: .sleep).rateBpm ?? .nan
}
