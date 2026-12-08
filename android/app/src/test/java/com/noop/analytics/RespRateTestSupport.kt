package com.noop.analytics

import com.noop.data.RrInterval

/** One range's rate, NaN when no window qualifies. */
internal fun respRateFromRR(rr: List<RrInterval>, start: Long, end: Long): Double =
    RespRateEstimator.estimate(rr, listOf(start to end), RespRateEstimator.Source.SLEEP).rateBpm ?: Double.NaN
