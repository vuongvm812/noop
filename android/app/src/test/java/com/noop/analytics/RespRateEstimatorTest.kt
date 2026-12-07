package com.noop.analytics

import com.noop.data.GravitySample
import com.noop.data.HrSample
import com.noop.data.RespSample
import com.noop.data.RrInterval
import java.util.Locale
import kotlin.math.cos
import kotlin.math.exp
import kotlin.math.roundToInt
import kotlin.math.sin
import kotlin.math.sqrt
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [RespRateEstimator]: recovery of VARYING injected rates, sparse 5.0/MG-shaped bursts, no-signal
 * refusal (noise, slow pressure waves, ectopics, over-counted beats), the quiet-window fallback and
 * source precedence. Swift twin: `RespRateEstimatorTests`, which shares the generator; [oracle] pins the
 * values its twin prints.
 */
class RespRateEstimatorTest {

    /** Deterministic generator, identical to the Swift twin (unsigned wrap-around arithmetic). */
    private class Lcg(var s: Long) {
        fun next(): Double {
            s = s * 6_364_136_223_846_793_005L + 1_442_695_040_888_963_407L
            return (s ushr 11).toDouble() / 9_007_199_254_740_992.0
        }
    }

    private val t0 = 1_700_006_400L // a UTC midnight

    /**
     * Optional artifacts: a non-breathing AR(2) resonance at [waveHz] (0.03 Hz wide, [waveSdMs]
     * strong), premature/compensatory beat pairs 20 % deep, and duplicated rows.
     */
    private fun beats(
        start: Long, seconds: Double, hr: Double, bpm: Double, ampMs: Double,
        jitterMs: Double = 10.0, seed: Long = 7, waveHz: Double = 0.0, waveSdMs: Double = 0.0,
        ectopicShare: Double = 0.0, duplicateShare: Double = 0.0,
    ): List<RrInterval> {
        val rng = Lcg(seed)
        val extra = Lcg(seed + 99_991)
        val r = exp(-Math.PI * 0.03 / 4.0)
        val a1 = 2.0 * r * cos(2.0 * Math.PI * waveHz / 4.0)
        val a2 = -r * r
        val gain = waveSdMs / sqrt((1.0 - a2) / 12.0 / ((1.0 + a2) * ((1.0 - a2) * (1.0 - a2) - a1 * a1)))
        var x1 = 0.0
        var x2 = 0.0
        var step = -400
        var compensate = false
        val out = ArrayList<RrInterval>()
        var t = 0.0
        while (t < seconds) {
            var rr = 60_000.0 / hr + ampMs * sin(2.0 * Math.PI * bpm / 60.0 * t) +
                jitterMs * (2.0 * rng.next() - 1.0)
            if (waveSdMs > 0) {
                while (step <= (t * 4.0).toInt()) {
                    val x = a1 * x1 + a2 * x2 + extra.next() - 0.5
                    x2 = x1
                    x1 = x
                    step++
                }
                rr += gain * x1
            }
            if (compensate) {
                rr *= 1.2
                compensate = false
            } else if (ectopicShare > 0 && extra.next() < ectopicShare) {
                rr *= 0.8
                compensate = true
            }
            val ms = rr.roundToInt()
            t += ms / 1000.0
            out.add(RrInterval("t", start + t.toLong(), ms))
            if (duplicateShare > 0 && extra.next() < duplicateShare) out.add(RrInterval("t", start + t.toLong(), ms))
        }
        return out
    }

    private fun bursts(
        count: Int, burstS: Double, everyS: Long, hr: Double, bpm: Double, ampMs: Double,
    ): List<RrInterval> = (0 until count).flatMap { i ->
        beats(t0 + i * everyS, burstS, hr, bpm, ampMs, seed = 100L + i)
    }

    private fun estimate(rr: List<RrInterval>, seconds: Long) =
        RespRateEstimator.estimate(rr, listOf(t0 to t0 + seconds), RespRateEstimator.Source.SLEEP)

    private fun rate(rr: List<RrInterval>, seconds: Long) = estimate(rr, seconds).rateBpm

    @Test
    fun recoversVaryingRatesAcrossHrAndAmplitude() {
        val cases = listOf(
            Triple(8.5, 52.0, 60.0), Triple(11.0, 48.0, 45.0), Triple(13.5, 65.0, 30.0),
            Triple(16.0, 58.0, 25.0), Triple(19.0, 72.0, 40.0), Triple(21.5, 80.0, 20.0),
            Triple(24.0, 66.0, 35.0),
        )
        for ((bpm, hr, amp) in cases) {
            val est = rate(beats(t0, 1800.0, hr, bpm, amp), 1800)
            assertNotNull("no estimate for $bpm", est)
            assertEquals(bpm, est!!, 0.5)
        }
    }

    @Test
    fun recoversVaryingRatesFromSparseBursts() {
        for (bpm in listOf(9.0, 12.0, 15.0, 18.0, 22.0)) {
            val rr = bursts(100, 65.0, 288, 62.0, bpm, 35.0)
            assertTrue(rr.size in 6_001 until 8_000)
            assertTrue("fixture must share timestamps", rr.map { it.ts }.toSet().size < rr.size)
            assertEquals(bpm, rate(rr, 86_400)!!, 0.6)
        }
    }

    @Test
    fun gapsSplicesAndEctopicsDoNotBreakTheEstimate() {
        val rr = (
            beats(t0, 200.0, 60.0, 14.0, 40.0) +
                beats(t0 + 245, 200.0, 60.0, 14.0, 40.0, seed = 8) +
                beats(t0 + 700, 200.0, 60.0, 14.0, 40.0, seed = 9)
            ).toMutableList()
        for (i in 20 until rr.size step 37) rr[i] = RrInterval("t", rr[i].ts, 1700)
        assertEquals(14.0, rate(rr, 900)!!, 0.6)
    }

    @Test
    fun noRespiratoryModulationReturnsNull() {
        for (seed in 1L..8L) {
            for (jitter in listOf(5.0, 40.0, 120.0)) {
                val rr = beats(t0, 7200.0, 58.0, 0.0, 0.0, jitter, seed)
                assertNull("seed $seed jitter $jitter", rate(rr, 7200))
                val sparse = (0 until 40).flatMap { i ->
                    beats(t0 + i * 600, 70.0, 58.0, 0.0, 0.0, jitter, seed * 1000 + i)
                }
                assertNull("sparse seed $seed jitter $jitter", rate(sparse, 86_400))
            }
        }
    }

    @Test
    fun randomWalkReturnsNull() {
        for (seed in 1L..8L) {
            val rng = Lcg(seed)
            var level = 1000.0
            var t = 0.0
            val rr = ArrayList<RrInterval>()
            while (t < 7200) {
                level = minOf(maxOf(level + 40 * (rng.next() - 0.5), 800.0), 1300.0)
                t += level.roundToInt() / 1000.0
                rr.add(RrInterval("t", t0 + t.toLong(), level.roundToInt()))
            }
            assertNull("seed $seed", rate(rr, 7200))
        }
    }

    /** A blood-pressure (Mayer) resonance under the band leaks windows just above 8 bpm. */
    @Test
    fun slowPressureWaveReturnsNull() {
        for (seed in listOf(2L, 5L, 7L)) {
            for (hz in listOf(0.12, 0.13)) {
                val rr = beats(t0, 7200.0, 60.0, 0.0, 0.0, seed = seed, waveHz = hz, waveSdMs = 30.0)
                assertNull("seed $seed $hz Hz", rate(rr, 7200))
                val sparse = (0 until 40).flatMap { i ->
                    beats(t0 + i * 600, 65.0, 60.0, 0.0, 0.0, seed = seed * 1000 + i, waveHz = hz, waveSdMs = 30.0)
                }
                assertNull("sparse seed $seed $hz Hz", rate(sparse, 86_400))
            }
            val weak = beats(t0, 7200.0, 60.0, 15.0, 10.0, seed = seed, waveHz = 0.12, waveSdMs = 30.0)
            assertNull("weak breathing, seed $seed", rate(weak, 7200))
        }
    }

    /** The slow-wave guard must not cost real slow breathing. */
    @Test
    fun slowBreathingBesideASlowWaveIsRecovered() {
        for (bpm in listOf(8.5, 9.5)) {
            val rr = beats(t0, 1800.0, 55.0, bpm, 40.0, waveHz = 0.1, waveSdMs = 20.0)
            assertEquals(bpm, rate(rr, 1800)!!, 0.5)
        }
    }

    @Test
    fun ectopicPairsAloneReturnNullAndDoNotHideBreathing() {
        for (seed in listOf(1L, 2L, 8L)) {
            val rr = beats(t0, 7200.0, 60.0, 0.0, 0.0, seed = seed, ectopicShare = 0.1)
            assertNull("seed $seed", rate(rr, 7200))
        }
        val breathing = beats(t0, 1800.0, 60.0, 15.0, 35.0, ectopicShare = 0.05)
        assertEquals(15.0, rate(breathing, 1800)!!, 0.5)
    }

    /** +/-150 ms at ~2 beats per breath swings as far as an ectopic pair does and must survive. */
    @Test
    fun largeRsaIsNotRejectedAsEctopic() {
        val est = estimate(beats(t0, 1800.0, 50.0, 24.0, 150.0), 1799)
        assertEquals(24.0, est.rateBpm!!, 0.5)
        assertEquals(6, est.windowsAccepted)
    }

    @Test
    fun overCountedBeatsAreDroppedAndCleanOnesKept() {
        for (hr in listOf(45.0, 60.0, 120.0)) {
            for (share in listOf(0.0, 0.1, 0.2, 0.45)) {
                val full = beats(t0, 1800.0, hr, 15.0, 30.0, duplicateShare = share)
                val sparse = (0 until 20).flatMap { i ->
                    beats(t0 + i * 600, 65.0, hr, 15.0, 30.0, seed = 100L + i, duplicateShare = share)
                }
                if (share == 0.0) {
                    assertEquals("hr $hr", 15.0, rate(full, 1800)!!, 0.5)
                    assertEquals("hr $hr", 15.0, rate(sparse, 86_400)!!, 0.5)
                } else {
                    assertNull("hr $hr share $share", rate(full, 1800))
                    assertNull("sparse hr $hr share $share", rate(sparse, 86_400))
                }
            }
        }
    }

    @Test
    fun oneOverCountedFragmentDoesNotVoidCleanData() {
        val clean = beats(t0, 1800.0, 60.0, 15.0, 30.0)
        val bad = beats(t0 + 2400, 65.0, 60.0, 15.0, 30.0, duplicateShare = 0.45)
        assertEquals(15.0, rate(clean + bad, 3000)!!, 0.5)
    }

    /** One good window is a value on its own, but not when it is 1 of 12 analysed. */
    @Test
    fun isolatedWindowAmongManyRejectedGivesNoValue() {
        val good = beats(t0, 290.0, 60.0, 15.0, 40.0)
        assertNotNull(rate(good, 299))
        val noisy = good + (1 until 12).flatMap { i ->
            beats(t0 + i * 300, 290.0, 60.0, 0.0, 0.0, jitterMs = 40.0, seed = i.toLong())
        }
        val est = estimate(noisy, 3599)
        assertNull(est.rateBpm)
        assertEquals(0, est.windowsAccepted)
        assertEquals(12, est.windowsRejected)
    }

    @Test
    fun burstsTooShortReturnNull() {
        assertNull(rate(bursts(50, 15.0, 300, 60.0, 15.0, 40.0), 86_400))
    }

    @Test
    fun windowCountsAndQualityAreReported() {
        val est = estimate(beats(t0, 900.0, 60.0, 15.0, 40.0), 899)
        assertEquals(3, est.windowsAccepted)
        assertEquals(0, est.windowsRejected)
        assertEquals(0, est.bankedRanges)
        assertTrue(est.quality!! > 0.8)
    }

    @Test
    fun weightedMedianFollowsQuality() {
        assertEquals(14.0, RespRateEstimator.weightedMedian(listOf(10.0 to 0.1, 14.0 to 0.9, 20.0 to 0.1))!!, 0.0)
        assertEquals(15.0, RespRateEstimator.weightedMedian(listOf(10.0 to 0.5, 20.0 to 0.5))!!, 0.0)
        assertNull(RespRateEstimator.weightedMedian(emptyList()))
    }

    private fun stillGravity(from: Long, to: Long) = (from until to).map { GravitySample("t", it, 0.0, 0.0, 1.0) }

    private fun flatHr(from: Long, seconds: Long, bpm: Int) =
        (0 until seconds).map { HrSample("t", from + it, bpm) }

    @Test
    fun quietRangesNeedStillnessLowHrNoWorkoutAndWorn() {
        val hr = (0L until 1800L).map { HrSample("t", t0 + it, if (it >= 300 && it < 600) 95 else 55) }
        val grav = stillGravity(t0, t0 + 600) +
            (600L until 900L).map { GravitySample("t", t0 + it, if (it % 2 == 0L) 0.5 else 0.0, 0.0, 1.0) } +
            stillGravity(t0 + 900, t0 + 1800)
        val out = RespRateEstimator.quietRanges(
            t0, hr, grav, workouts = listOf(t0 + 950 to t0 + 1000), wristOff = listOf(t0 + 1300 to t0 + 1400),
        )
        // 0 quiet; 1 high HR; 2 moving; 3 workout; 4 off-wrist; 5 quiet.
        assertEquals(listOf(t0, t0 + 1500), out.map { it.first })
        assertTrue(RespRateEstimator.quietRanges(t0, hr, emptyList(), emptyList(), emptyList()).isEmpty())
    }

    @Test
    fun quietTileNeedsGravityAcrossIt() {
        // Tile 0 has gravity in its first minute only; tile 1 in four of its five minutes.
        val grav = stillGravity(t0, t0 + 60) + stillGravity(t0 + 360, t0 + 600)
        val out = RespRateEstimator.quietRanges(t0, flatHr(t0, 600, 55), grav, emptyList(), emptyList())
        assertEquals(listOf(t0 + 300), out.map { it.first })
    }

    private val profile = UserProfile(weightKg = 75.0, heightCm = 178.0, age = 30.0, sex = "male")

    @Test
    fun noSleepDayFallsBackToQuietWindows() {
        val start = t0 + 14 * 3600
        val res = AnalyticsEngine.analyzeDay(
            day = AnalyticsEngine.dayString(start, offsetSec = 0),
            rr = beats(start, 900.0, 60.0, 13.0, 40.0),
            dayHr = flatHr(start, 900, 60),
            dayGravity = stillGravity(start, start + 900),
            profile = profile,
        )
        assertTrue(res.sleepSessions.isEmpty())
        assertEquals(RespRateEstimator.Source.QUIET, res.respEstimate?.source)
        assertEquals(13.0, res.daily.respRateBpm!!, 0.5)
    }

    private val night = t0 + 3600 to t0 + 5 * 3600
    private val session = DetectedSleep(
        start = night.first, end = night.second, efficiency = 0.9,
        stages = listOf(StageSegment(night.first, night.second, "light")),
        restingHR = null, avgHRV = null,
    )
    private val afternoon = t0 + 14 * 3600

    @Test
    fun precedenceVendorThenSleepThenQuiet() {
        // Night breathes at 12; a quiet afternoon stretch breathes at 20.
        val rr = beats(night.first, 4 * 3600.0, 55.0, 12.0, 40.0) + beats(afternoon, 900.0, 55.0, 20.0, 40.0)
        fun run(vendor: List<RespSample>) = AnalyticsEngine.analyzeDay(
            day = AnalyticsEngine.dayString(t0 + 7 * 3600, offsetSec = 0),
            rr = rr, vendorResp = vendor, dayHr = flatHr(afternoon, 900, 55),
            dayGravity = stillGravity(afternoon, afternoon + 900),
            profile = profile, providedSleep = listOf(session),
        )
        val sleep = run(emptyList())
        assertEquals(RespRateEstimator.Source.SLEEP, sleep.respEstimate?.source)
        assertEquals(12.0, sleep.daily.respRateBpm!!, 0.5)

        val vendor = run((night.first..night.second step 300).map { RespSample("t", it, 17_000) })
        assertEquals(RespRateEstimator.Source.VENDOR, vendor.respEstimate?.source)
        assertEquals(17.0, vendor.daily.respRateBpm!!, 0.0)
    }

    @Test
    fun sleepDayNeverFallsBackToQuiet() {
        val res = AnalyticsEngine.analyzeDay(
            day = AnalyticsEngine.dayString(night.second, offsetSec = 0),
            rr = beats(afternoon, 900.0, 55.0, 20.0, 40.0),
            dayHr = flatHr(afternoon, 900, 55),
            dayGravity = stillGravity(afternoon, afternoon + 900),
            profile = profile, providedSleep = listOf(session),
        )
        assertNull(res.daily.respRateBpm)
        assertEquals(RespRateEstimator.Source.SLEEP, res.respEstimate?.source)
    }

    /** Swift<->Kotlin oracle: these are the Swift twin's values over the same generated input. */
    @Test
    fun oracle() {
        val cases = listOf(
            Triple(9.0, 50.0, 50.0), Triple(12.5, 61.0, 30.0), Triple(15.0, 70.0, 25.0), Triple(22.0, 66.0, 35.0),
        )
        val lines = ArrayList<String>()
        for ((bpm, hr, amp) in cases) {
            val full = beats(t0, 1500.0, hr, bpm, amp, jitterMs = 30.0)
            val sparse = bursts(20, 70.0, 410, hr, bpm, amp)
            for (rr in listOf(full, sparse)) {
                val e = estimate(rr, 9000)
                lines.add(
                    String.format(
                        Locale.US, "%.2f %d %d %.4f",
                        e.rateBpm ?: -1.0, e.windowsAccepted, e.windowsRejected, e.quality ?: -1.0,
                    ),
                )
            }
        }
        // The artifact paths: ectopic threshold, slow-wave guard (value and veto), over-count drop.
        val artifacts = listOf(
            beats(t0, 1500.0, 60.0, 15.0, 35.0, jitterMs = 30.0, ectopicShare = 0.1),
            beats(t0, 7200.0, 60.0, 16.0, 22.0, jitterMs = 30.0, waveHz = 0.12, waveSdMs = 30.0),
            beats(t0, 7200.0, 60.0, 16.0, 26.0, jitterMs = 30.0, waveHz = 0.12, waveSdMs = 30.0),
            (0 until 20).flatMap { i ->
                beats(t0 + i * 410, 70.0, 60.0, 15.0, 30.0, seed = 100L + i, duplicateShare = 0.05)
            },
        )
        for (rr in artifacts) {
            val e = estimate(rr, 9000)
            lines.add(
                String.format(
                    Locale.US, "%.2f %d %d %.4f",
                    e.rateBpm ?: -1.0, e.windowsAccepted, e.windowsRejected, e.quality ?: -1.0,
                ),
            )
        }
        assertEquals(
            listOf(
                "9.01 5 1 0.8024", "9.00 20 5 0.9277",
                "12.50 5 1 0.6805", "12.49 20 5 0.9010",
                "15.01 5 1 0.6513", "15.00 20 5 0.8862",
                "21.98 5 1 0.7477", "22.00 20 5 0.9188",
                "14.97 4 2 0.4259", "-1.00 0 25 -1.0000", "16.01 11 14 0.3258", "14.29 16 9 0.7302",
            ),
            lines,
        )
    }
}
