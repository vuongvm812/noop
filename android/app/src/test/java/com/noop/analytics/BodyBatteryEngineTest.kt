package com.noop.analytics

import com.noop.data.GravitySample
import com.noop.data.HrSample
import java.util.Locale
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/** Synthetic days shared with the Swift package tests; [expected] is its stdout, verbatim. */
class BodyBatteryEngineTest {

    private val dayStart = 1_699_999_200L

    private fun at(minutes: Int): Long = dayStart + minutes * 60L

    private fun day(
        name: String,
        charge: Double?,
        rest: Double?,
        previousEnd: Double? = null,
        hrvRatio: Double? = null,
        stress: Double,
        workout: Boolean = false,
        endMinute: Int = 1440,
        sleeps: List<Pair<Int, Int>> = listOf(-60 to 420, 1380 to 1500),
    ): Pair<String, BodyBatteryEngine.Inputs> {
        val hr = ArrayList<HrSample>()
        val gravity = ArrayList<GravitySample>()
        for (m in 0 until endMinute) {
            val training = workout && m >= 1020 && m < 1080
            val bpm = if (m < 420) 52 else if (training) 165 else 68 + m % 7
            hr.add(HrSample(deviceId = "d", ts = at(m), bpm = bpm))
            val swing = training && m % 2 == 0
            gravity.add(
                GravitySample(deviceId = "d", ts = at(m), x = if (swing) 1.0 else 0.0, y = 0.0,
                    z = if (swing) 0.0 else 1.0),
            )
        }
        val hours = (0 until endMinute / 60).map { h ->
            val masked = workout && h == 17
            DaytimeStress.HourPoint(
                hour = h, startTs = at(h * 60), level = if (masked) null else stress, meanHr = 70.0,
                rmssd = null, maskedForActivity = masked, asleep = h < 6 || h >= 22,
            )
        }
        return name to BodyBatteryEngine.Inputs(
            dayStartTs = dayStart, endTs = at(endMinute), charge = charge, rest = rest,
            previousEnd = previousEnd, hrvRatio = hrvRatio,
            sleeps = sleeps.map { BodyBatteryEngine.SleepSpan(at(it.first), at(it.second)) },
            stressHours = hours, hr = hr, gravity = gravity, restingHR = 52.0, maxHR = 188.0,
        )
    }

    private fun cases() = listOf(
        day("restful", 82.0, 88.0, previousEnd = 30.0, hrvRatio = 1.1, stress = 0.4),
        day("stressful", 55.0, 60.0, previousEnd = 30.0, hrvRatio = 0.9, stress = 2.6),
        day("workout", 70.0, 75.0, stress = 1.5, workout = true),
        day("chargeOnly", 64.0, null, stress = 1.5),
        day("restOnly", null, 71.0, stress = 1.5),
        day("carried", null, null, previousEnd = 22.0, stress = 1.5),
        day("coldStart", null, null, stress = 1.5),
        day("partial", 70.0, 75.0, hrvRatio = 3.0, stress = 1.2, endMinute = 607),
        day("splitNight", 70.0, 75.0, previousEnd = 40.0, stress = 1.5, sleeps = listOf(-90 to 180, 270 to 420)),
        day("longNap", 60.0, 55.0, stress = 1.5, sleeps = listOf(120 to 360, 780 to 1080)),
        day("noNight", 60.0, 55.0, previousEnd = 40.0, stress = 1.5, sleeps = emptyList()),
        day("overlap", 70.0, 75.0, stress = 1.5, sleeps = listOf(0 to 300, 240 to 420, 60 to 120)),
        "scoreOnly" to BodyBatteryEngine.Inputs(dayStartTs = dayStart, endTs = at(1440), charge = 66.0),
        "empty" to BodyBatteryEngine.Inputs(dayStartTs = dayStart, endTs = at(1440)),
    )

    private fun f(v: Double): String = String.format(Locale.US, "%.9f", v)

    private fun dump(): String = cases().flatMap { (name, input) ->
        val r = BodyBatteryEngine.compute(input) ?: return@flatMap listOf("$name nil")
        val hourly = (3 until r.points.size step 4).joinToString(",") { f(r.points[it].level) }
        listOf(
            "$name ${r.startSource.raw} start=${f(r.startLevel)} end=${f(r.endLevel)} " +
                "charged=${f(r.charged)} drained=${f(r.drained)} " +
                "overnight=${r.overnightRecharge?.let { f(it) } ?: "nil"} n=${r.points.size}",
            "$name levels $hourly",
        )
    }.joinToString("\n")

    @Test
    fun matchesTheSwiftOracle() {
        assertEquals(expected, dump())
    }

    @Test
    fun nothingToModelIsNull() {
        assertNull(BodyBatteryEngine.compute(BodyBatteryEngine.Inputs(dayStartTs = 0L, endTs = 86_400L)))
    }

    @Test
    fun weeklyDigestFillKeepsTheWatchValue() {
        assertEquals(
            mapOf("a" to 40.0, "b" to 20.0),
            WeeklyDigestInputs.filledRecharge(mapOf("a" to 40.0), mapOf("a" to 10.0, "b" to 20.0)),
        )
    }

    private val expected = listOf(
        "restful chargeAndRest start=83.800000000 end=100.000000000 charged=70.000000000 drained=0.000000000 overnight=64.008000000 n=96",
        "restful levels 37.685714286,45.371428571,53.057142857,60.742857143,68.428571429,76.114285714,83.800000000,86.200000000,88.600000000,91.000000000,93.400000000,95.800000000,98.200000000,100.000000000,100.000000000,100.000000000,100.000000000,100.000000000,100.000000000,100.000000000,100.000000000,100.000000000,100.000000000,100.000000000",
        "stressful chargeAndRest start=56.500000000 end=6.840000000 charged=33.340000000 drained=56.500000000 overnight=33.340000000 n=96",
        "stressful levels 33.785714286,37.571428571,41.357142857,45.142857143,48.928571429,52.714285714,56.500000000,52.100000000,47.700000000,43.300000000,38.900000000,34.500000000,30.100000000,25.700000000,21.300000000,16.900000000,12.500000000,8.100000000,3.700000000,0.000000000,0.000000000,0.000000000,0.000000000,6.840000000",
        "workout chargeAndRest start=71.500000000 end=8.500000000 charged=68.000000000 drained=71.500000000 overnight=68.000000000 n=96",
        "workout levels 20.500000000,29.000000000,37.500000000,46.000000000,54.500000000,63.000000000,71.500000000,68.750000000,66.000000000,63.250000000,60.500000000,57.750000000,55.000000000,52.250000000,49.500000000,46.750000000,44.000000000,12.450000000,9.700000000,6.950000000,4.200000000,1.450000000,0.000000000,8.500000000",
        "chargeOnly charge start=64.000000000 end=28.000000000 charged=64.000000000 drained=44.000000000 overnight=64.000000000 n=96",
        "chargeOnly levels 16.000000000,24.000000000,32.000000000,40.000000000,48.000000000,56.000000000,64.000000000,61.250000000,58.500000000,55.750000000,53.000000000,50.250000000,47.500000000,44.750000000,42.000000000,39.250000000,36.500000000,33.750000000,31.000000000,28.250000000,25.500000000,22.750000000,20.000000000,28.000000000",
        "restOnly rest start=71.000000000 end=35.260000000 charged=66.080000000 drained=44.000000000 overnight=66.080000000 n=96",
        "restOnly levels 21.440000000,29.700000000,37.960000000,46.220000000,54.480000000,62.740000000,71.000000000,68.250000000,65.500000000,62.750000000,60.000000000,57.250000000,54.500000000,51.750000000,49.000000000,46.250000000,43.500000000,40.750000000,38.000000000,35.250000000,32.500000000,29.750000000,27.000000000,35.260000000",
        "carried carried start=22.000000000 end=42.000000000 charged=64.000000000 drained=44.000000000 overnight=nil n=96",
        "carried levels 30.000000000,38.000000000,46.000000000,54.000000000,62.000000000,70.000000000,78.000000000,75.250000000,72.500000000,69.750000000,67.000000000,64.250000000,61.500000000,58.750000000,56.000000000,53.250000000,50.500000000,47.750000000,45.000000000,42.250000000,39.500000000,36.750000000,34.000000000,42.000000000",
        "coldStart neutral start=50.000000000 end=64.000000000 charged=58.000000000 drained=44.000000000 overnight=nil n=96",
        "coldStart levels 58.000000000,66.000000000,74.000000000,82.000000000,90.000000000,98.000000000,100.000000000,97.250000000,94.500000000,91.750000000,89.000000000,86.250000000,83.500000000,80.750000000,78.000000000,75.250000000,72.500000000,69.750000000,67.000000000,64.250000000,61.500000000,58.750000000,56.000000000,64.000000000",
        "partial chargeAndRest start=71.500000000 end=64.541666667 charged=71.500000000 drained=6.958333333 overnight=71.500000000 n=41",
        "partial levels 7.750000000,18.375000000,29.000000000,39.625000000,50.250000000,60.875000000,71.500000000,69.200000000,66.900000000,64.600000000",
        "splitNight chargeAndRest start=71.500000000 end=24.750000000 charged=38.008928571 drained=53.258928571 overnight=44.250000000 n=96",
        "splitNight levels 46.910714286,53.821428571,60.732142857,56.392857143,57.678571429,64.589285714,71.500000000,68.750000000,66.000000000,63.250000000,60.500000000,57.750000000,55.000000000,52.250000000,49.500000000,46.750000000,44.000000000,41.250000000,38.500000000,35.750000000,33.000000000,30.250000000,27.500000000,24.750000000",
        "longNap chargeAndRest start=58.500000000 end=59.250000000 charged=65.700000000 drained=41.250000000 overnight=29.200000000 n=96",
        "longNap levels 32.050000000,29.300000000,36.600000000,43.900000000,51.200000000,58.500000000,55.750000000,53.000000000,50.250000000,47.500000000,44.750000000,42.000000000,39.250000000,46.550000000,53.850000000,61.150000000,68.450000000,75.750000000,73.000000000,70.250000000,67.500000000,64.750000000,62.000000000,59.250000000",
        "noNight chargeAndRest start=58.500000000 end=9.000000000 charged=18.500000000 drained=49.500000000 overnight=nil n=96",
        "noNight levels 43.083333333,46.166666667,49.250000000,52.333333333,55.416666667,58.500000000,55.750000000,53.000000000,50.250000000,47.500000000,44.750000000,42.000000000,39.250000000,36.500000000,33.750000000,31.000000000,28.250000000,25.500000000,22.750000000,20.000000000,17.250000000,14.500000000,11.750000000,9.000000000",
        "overlap chargeAndRest start=71.500000000 end=24.750000000 charged=59.500000000 drained=46.750000000 overnight=59.500000000 n=96",
        "overlap levels 20.500000000,29.000000000,37.500000000,46.000000000,54.500000000,63.000000000,71.500000000,68.750000000,66.000000000,63.250000000,60.500000000,57.750000000,55.000000000,52.250000000,49.500000000,46.750000000,44.000000000,41.250000000,38.500000000,35.750000000,33.000000000,30.250000000,27.500000000,24.750000000",
        "scoreOnly charge start=66.000000000 end=66.000000000 charged=0.000000000 drained=0.000000000 overnight=nil n=96",
        "scoreOnly levels 66.000000000,66.000000000,66.000000000,66.000000000,66.000000000,66.000000000,66.000000000,66.000000000,66.000000000,66.000000000,66.000000000,66.000000000,66.000000000,66.000000000,66.000000000,66.000000000,66.000000000,66.000000000,66.000000000,66.000000000,66.000000000,66.000000000,66.000000000,66.000000000",
        "empty nil",
    ).joinToString("\n")
}
