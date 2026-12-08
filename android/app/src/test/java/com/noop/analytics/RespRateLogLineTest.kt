package com.noop.analytics

import com.noop.analytics.RespRateEstimator.Estimate
import com.noop.analytics.RespRateEstimator.Source
import org.junit.Assert.assertEquals
import org.junit.Test

/**
 * Pins the per-day resp diagnostic (#1331). Swift twin: `RespRateLogLineTests`.
 *
 * CHANGED EXPECTATIONS: the line used to be `rpm=` alone for a value, and to infer a cause from the main
 * night's beat-accuracy for a nil. The estimator now reports what it did itself.
 */
class RespRateLogLineTest {

    private fun line(e: Estimate?, beatAccurate: Double? = null, rrIntegrity: String? = null) =
        IntelligenceEngine.respRateLogLine("2026-08-26", e, beatAccurate, rrIntegrity)

    @Test
    fun aRateCarriesMethodSourceWindowsAndQuality() {
        val e = Estimate(14.26, Source.SLEEP, windowsAccepted = 40, windowsRejected = 15, quality = 0.714)
        assertEquals(
            "resp day=2026-08-26 rpm=14.3 method=lomb-scargle source=sleep windows=40/55 quality=0.71",
            line(e, 0.9, "plausible"),
        )
    }

    @Test
    fun tiesRoundHalfUp() {
        for ((rate, shown) in listOf(14.25 to "14.3", 14.35 to "14.4", 12.45 to "12.5")) {
            val e = Estimate(rate, Source.SLEEP, windowsAccepted = 1, quality = 0.125)
            assertEquals(
                "resp day=2026-08-26 rpm=$shown method=lomb-scargle source=sleep windows=1/1 quality=0.13",
                line(e),
            )
        }
    }

    @Test
    fun aQuietNilCarriesTheMeasurements() {
        val e = Estimate(null, Source.QUIET, windowsRejected = 3, bankedRanges = 1)
        assertEquals(
            "resp day=2026-08-26 rpm=nil method=lomb-scargle source=quiet windows=0/3 quality=nil" +
                " bankedRanges=1 nightBeatAccurate=0.45 rrIntegrity=crossSecondOverCount",
            line(e, 0.45, "crossSecondOverCount"),
        )
    }

    @Test
    fun nanFractionAndUnknownIntegrity() {
        assertEquals(
            "resp day=2026-08-26 rpm=nil method=lomb-scargle source=sleep windows=0/0 quality=nil" +
                " nightBeatAccurate=NaN rrIntegrity=unknown",
            line(Estimate(null, Source.SLEEP), Double.NaN),
        )
    }

    @Test
    fun vendorAndMissingEstimate() {
        assertEquals(
            "resp day=2026-08-26 rpm=17.0 method=vendor source=sleep",
            line(Estimate(17.0, Source.VENDOR)),
        )
        assertEquals("resp day=2026-08-26 rpm=nil", line(null))
    }
}
