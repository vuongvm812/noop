package com.noop.analytics

import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min
import kotlin.math.sqrt

/*
 * Pulse arrival time: the delay from an ECG R peak to the foot of the pulse in the optical windows banked
 * over the same seconds. Same operations in the same order as `EcgPulseArrival.swift`, so the two produce
 * identical output. A relative vascular-timing figure: it is not a blood pressure.
 */

/** One banked optical window: its first sample's time and its reconstructed samples. */
class EcgOpticalWindow(val time: Double, val values: DoubleArray, val burst: Int?)

enum class EcgPulseArrivalStatus(val wire: String) {
    MEASURED("measured"),
    NO_OPTICAL("no_optical"),
    NO_SUBSECOND("no_subsecond"),
    TOO_FEW_WINDOWS("too_few_windows"),
    IRREGULAR_TIMING("irregular_timing"),
    RATE_DISAGREES("rate_disagrees"),
    TOO_FEW_BEATS("too_few_beats"),
    INCONSISTENT("inconsistent"),
}

data class EcgPulseArrivalResult(
    val status: EcgPulseArrivalStatus,
    val opticalRateHz: Double?,
    val meanMs: Double?,
    val sdMs: Double?,
    val beatsUsed: Int,
    val beatsEligible: Int,
)

object EcgPulseArrival {
    const val MIN_DELAY_SECONDS = 0.10
    const val MAX_DELAY_SECONDS = 0.45
    const val MIN_BEATS = 20
    const val MAX_SD_MS = 60.0
    const val MAX_RESIDUAL_SECONDS = 0.020
    private const val MIN_RATE_HZ = 15.0
    private const val HR_TOLERANCE = 0.10
    private const val GRID_STEP = 0.002

    /** One stretch of contiguous optical samples: sample i is at `start + i / rate`. */
    private class Run(val start: Double, val values: DoubleArray)

    /** Swift twin: `EcgPulseArrival.refused`. */
    private fun refused(status: EcgPulseArrivalStatus, rate: Double? = null, used: Int = 0, eligible: Int = 0) =
        EcgPulseArrivalResult(status, rate, null, null, used, eligible)

    /** Swift twin: `EcgPulseArrival.analyze`. */
    fun analyze(rTimes: List<Double>, rrMs: List<Double>, windows: List<EcgOpticalWindow>): EcgPulseArrivalResult {
        if (windows.isEmpty()) return refused(EcgPulseArrivalStatus.NO_OPTICAL)
        val grouped = group(windows)
        var samples = 0.0
        var seconds = 0.0
        var intervals = 0
        for (run in grouped) {
            if (run.size < 2) continue
            for (i in 0 until run.size - 1) samples += run[i].values.size.toDouble()
            seconds += run[run.size - 1].time - run[0].time
            intervals += run.size - 1
        }
        if (intervals < 10 || seconds <= 0) return refused(EcgPulseArrivalStatus.TOO_FEW_WINDOWS)
        val rate = samples / seconds
        if (rate < MIN_RATE_HZ) return refused(EcgPulseArrivalStatus.IRREGULAR_TIMING)

        var runs = ArrayList<Run>()
        var residual = 0.0
        var points = 0
        for (run in grouped) {
            if (run.size < 2) continue
            var before = 0.0
            val offsets = ArrayList<Double>()
            val values = DoubleArray(run.sumOf { it.values.size })
            var at = 0
            for (window in run) {
                offsets.add(window.time - run[0].time - before / rate)
                before += window.values.size.toDouble()
                window.values.copyInto(values, at)
                at += window.values.size
            }
            var sum = 0.0
            for (o in offsets) sum += o
            val mean = sum / offsets.size.toDouble()
            for (o in offsets) residual += abs(o - mean)
            points += offsets.size
            runs.add(Run(run[0].time + mean, values))
        }
        if (residual / points.toDouble() > MAX_RESIDUAL_SECONDS) {
            return refused(EcgPulseArrivalStatus.IRREGULAR_TIMING)
        }

        // The systolic upstroke is the steeper limb, so it decides which way up the signal is.
        var skew = 0.0
        for (run in runs) {
            for (i in 1 until run.values.size) {
                val d = run.values[i] - run.values[i - 1]
                skew += d * d * d
            }
        }
        if (skew < 0) {
            runs = ArrayList(runs.map { r -> Run(r.start, DoubleArray(r.values.size) { -r.values[it] }) })
        }

        val beatSeconds = rrMs.filter { it >= 270 && it <= 2000 }.sorted()
        if (beatSeconds.isEmpty()) return refused(EcgPulseArrivalStatus.TOO_FEW_BEATS, rate)
        val ecgInterval = median(beatSeconds) / 1000.0
        val pulse = pulseInterval(runs, rate, ecgInterval)
            ?: return refused(EcgPulseArrivalStatus.TOO_FEW_BEATS, rate)
        if (abs(pulse - ecgInterval) / ecgInterval > HR_TOLERANCE) {
            return refused(EcgPulseArrivalStatus.RATE_DISAGREES, rate)
        }

        val delays = ArrayList<Double>()
        val heights = ArrayList<Double>()
        var eligible = 0
        var k = 0
        for (r in rTimes) {
            while (k < runs.size && end(runs[k], rate) < r + 0.80) k += 1
            if (k >= runs.size) break
            val run = runs[k]
            if (r < run.start) continue
            eligible += 1
            val found = foot(run, rate, r) ?: continue
            if (found.first < MIN_DELAY_SECONDS || found.first > MAX_DELAY_SECONDS) continue
            delays.add(found.first)
            heights.add(found.second)
        }
        if (delays.isEmpty()) return refused(EcgPulseArrivalStatus.TOO_FEW_BEATS, rate, eligible = eligible)

        // Weak or outsized pulses, then delays far from the rest.
        val typical = median(heights.sorted())
        val clear = ArrayList<Double>()
        for ((i, delay) in delays.withIndex()) {
            if (heights[i] >= 0.3 * typical && heights[i] <= 3.0 * typical) clear.add(delay)
        }
        if (clear.isEmpty()) return refused(EcgPulseArrivalStatus.TOO_FEW_BEATS, rate, eligible = eligible)
        val centre = median(clear.sorted())
        val spread = median(clear.map { abs(it - centre) }.sorted())
        val limit = max(0.050, 3.0 * 1.4826 * spread)
        val kept = clear.filter { abs(it - centre) <= limit }
        if (kept.size < MIN_BEATS || kept.size * 2 < eligible) {
            return refused(EcgPulseArrivalStatus.TOO_FEW_BEATS, rate, kept.size, eligible)
        }
        var sum = 0.0
        for (v in kept) sum += v
        val mean = sum / kept.size.toDouble()
        var squares = 0.0
        for (v in kept) squares += (v - mean) * (v - mean)
        val sd = sqrt(squares / (kept.size - 1).toDouble())
        if (sd * 1000.0 > MAX_SD_MS) return refused(EcgPulseArrivalStatus.INCONSISTENT, rate, kept.size, eligible)
        return EcgPulseArrivalResult(
            EcgPulseArrivalStatus.MEASURED, rate, mean * 1000.0, sd * 1000.0, kept.size, eligible,
        )
    }

    /** Windows in time order, split where one does not follow its predecessor. */
    private fun group(windows: List<EcgOpticalWindow>): List<List<EcgOpticalWindow>> {
        val sorted = windows.filter { it.values.isNotEmpty() }.sortedBy { it.time }
        val out = ArrayList<ArrayList<EcgOpticalWindow>>()
        for (window in sorted) {
            val last = out.lastOrNull()?.lastOrNull()
            if (last != null && window.burst == last.burst && window.values.size == last.values.size &&
                window.time - last.time > 0.5 && window.time - last.time < 1.5
            ) {
                out[out.size - 1].add(window)
            } else {
                out.add(arrayListOf(window))
            }
        }
        return out
    }

    private fun end(run: Run, rate: Double): Double = run.start + (run.values.size - 1).toDouble() / rate

    /** Catmull-Rom value and slope (per second) at time [t] inside the run. */
    private fun sample(run: Run, rate: Double, t: Double): Pair<Double, Double> {
        val n = run.values.size
        val at = (t - run.start) * rate
        var i = at.toInt()
        if (i < 0) i = 0
        if (i > n - 2) i = n - 2
        val u = at - i.toDouble()
        val p1 = run.values[i]
        val p2 = run.values[i + 1]
        val p0 = if (i > 0) run.values[i - 1] else p1
        val p3 = if (i + 2 < n) run.values[i + 2] else p2
        val a = -p0 + p2
        val b = 2.0 * p0 - 5.0 * p1 + 4.0 * p2 - p3
        val c = -p0 + 3.0 * p1 - 3.0 * p2 + p3
        val value = 0.5 * (2.0 * p1 + a * u + b * u * u + c * u * u * u)
        val slope = 0.5 * (a + 2.0 * b * u + 3.0 * c * u * u) * rate
        return value to slope
    }

    /** Median interval between steep upstrokes, used only to check the measured rate. */
    private fun pulseInterval(runs: List<Run>, rate: Double, expected: Double): Double? {
        val intervals = ArrayList<Double>()
        val separation = max(0.25, 0.6 * expected)
        for (run in runs) {
            val n = run.values.size
            if (n < 3) continue
            val rises = DoubleArray(n)
            for (i in 1 until n - 1) rises[i] = (run.values[i + 1] - run.values[i - 1]) / 2.0
            val ordered = rises.sortedArray()
            val strong = 0.4 * ordered[(n - 1) * 95 / 100]
            if (strong <= 0) continue
            val peaks = ArrayList<Pair<Double, Double>>()
            for (i in 1 until n - 1) {
                if (!(rises[i] > strong && rises[i] > rises[i - 1] && rises[i] >= rises[i + 1])) continue
                // Parabolic refinement between samples.
                val den = rises[i - 1] - 2.0 * rises[i] + rises[i + 1]
                val shift = if (den < 0) 0.5 * (rises[i - 1] - rises[i + 1]) / den else 0.0
                val time = (i.toDouble() + shift) / rate
                val last = peaks.lastOrNull()
                if (last != null && time - last.first < separation) {
                    if (rises[i] > last.second) peaks[peaks.size - 1] = time to rises[i]
                } else {
                    peaks.add(time to rises[i])
                }
            }
            if (peaks.size < 2) continue
            for (i in 1 until peaks.size) {
                val d = peaks[i].first - peaks[i - 1].first
                if (d >= 0.27 && d <= 2.0) intervals.add(d)
            }
        }
        if (intervals.size < 5) return null
        return median(intervals.sorted())
    }

    /** Intersecting tangents: delay from [r] to the foot, and the pulse height. */
    private fun foot(run: Run, rate: Double, r: Double): Pair<Double, Double>? {
        val from = r + 0.08
        val count = (0.57 / GRID_STEP).toInt()
        var best = 0.0
        var at = -1
        for (i in 0..count) {
            val s = sample(run, rate, from + i.toDouble() * GRID_STEP).second
            if (s > best) {
                best = s
                at = i
            }
        }
        // A maximum at the edge of the search belongs to a rise outside it.
        if (at <= 0 || at >= count) return null
        val steep = from + at.toDouble() * GRID_STEP
        val top = sample(run, rate, steep).first
        var low = top
        var t = steep
        while (t >= r && t >= steep - 0.30 && t >= run.start) {
            val v = sample(run, rate, t).first
            if (v < low) low = v
            t -= GRID_STEP
        }
        var high = top
        t = steep
        val limit = min(steep + 0.35, end(run, rate))
        while (t <= limit) {
            val v = sample(run, rate, t).first
            if (v > high) high = v
            t += GRID_STEP
        }
        if (high - low <= 0) return null
        val crossing = steep - (top - low) / best
        return (crossing - r) to (high - low)
    }

    /** [sorted] must be ascending. */
    private fun median(sorted: List<Double>): Double {
        if (sorted.isEmpty()) return 0.0
        val m = sorted.size / 2
        return if (sorted.size % 2 == 1) sorted[m] else (sorted[m - 1] + sorted[m]) / 2.0
    }
}
