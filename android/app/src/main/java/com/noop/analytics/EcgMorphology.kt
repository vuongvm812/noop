package com.noop.analytics

import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min
import kotlin.math.sqrt

/*
 * One averaged beat per capture, then wave edges on that template. Same operations in the same order as
 * `EcgMorphology.swift`, so the two produce identical output. Amplitude is the strap's own units; the
 * intervals are timing estimates, not medical measurements.
 */

data class EcgMorphology(
    val template: List<Double>,
    val rIndex: Int,
    val rateHz: Double,
    val beatsUsed: Int,
    val beatsConsidered: Int,
    val fiducials: Fiducials,
    val prMs: Double?,
    val qrsMs: Double?,
    val qtMs: Double?,
    val qtcBazettMs: Double?,
    /** The value `ecgCapture.qtcMs` stores. */
    val qtcFridericiaMs: Double?,
    /** 0..1, how clearly a P wave recurs before the QRS across the averaged beats. */
    val pWaveScore: Double,
) {
    /** Positions in [template]; null when the wave could not be delineated. */
    data class Fiducials(
        val pOnset: Int?,
        val pPeak: Int?,
        val pOffset: Int?,
        val qrsOnset: Int?,
        val qrsOffset: Int?,
        val tPeak: Int?,
        val tOffset: Int?,
    )
}

/** One contiguous stretch of usable samples and the R peaks inside it. */
class EcgStretch(val samples: DoubleArray, val peaks: List<Int>)

object EcgMorphologyAnalyzer {
    const val MIN_RATE_HZ = 100.0
    const val MIN_BEATS = 8
    const val MAX_BEATS = 400
    const val MIN_BEAT_CORRELATION = 0.85
    const val MIN_P_WAVE_SCORE_FOR_PR = 0.35
    private const val PRE_SECONDS = 0.35
    private const val MIN_POST_SECONDS = 0.40
    private const val MAX_POST_SECONDS = 0.70
    private const val SIZE_FLOOR = 0.02
    private const val SIZE_FULL = 0.07
    private const val ONSET_FRACTION = 0.05
    private const val OFFSET_FRACTION = 0.05
    private const val P_FRACTION = 0.30
    private const val T_OVERSHOOT = 0.10

    /** Swift twin: `EcgMorphologyAnalyzer.analyze`. */
    fun analyze(stretches: List<EcgStretch>, rateHz: Double): EcgMorphology? {
        if (!(rateHz >= MIN_RATE_HZ) || !rateHz.isFinite()) return null
        val intervals = ArrayList<Double>()
        for (stretch in stretches) {
            for (i in 1 until stretch.peaks.size) {
                val seconds = (stretch.peaks[i] - stretch.peaks[i - 1]).toDouble() / rateHz
                if (seconds >= 0.27 && seconds <= 2.0) intervals.add(seconds)
            }
        }
        if (intervals.isEmpty()) return null
        val rr = median(intervals.toDoubleArray())
        val pre = (rateHz * PRE_SECONDS).toInt()
        val post = (rateHz * min(MAX_POST_SECONDS, max(MIN_POST_SECONDS, 0.75 * rr))).toInt()
        val length = pre + post

        val beats = ArrayList<DoubleArray>()
        for (stretch in stretches) {
            if (beats.size >= MAX_BEATS) break
            val flat = removeBaseline(smooth(stretch.samples, rateHz), stretch.peaks, rateHz)
            for (r in stretch.peaks) {
                if (r - pre < 0 || r + post > flat.size) continue
                if (beats.size >= MAX_BEATS) break
                beats.add(flat.copyOfRange(r - pre, r + post))
            }
        }
        if (beats.size < MIN_BEATS) return null

        val reference = pointwise(beats, length, 0.5)
        val from = max(0, pre - (rateHz * 0.10).toInt())
        val to = min(length, pre + (rateHz * 0.40).toInt())
        val kept = ArrayList<DoubleArray>()
        for (beat in beats) {
            if (correlation(beat, reference, from, to) >= MIN_BEAT_CORRELATION) kept.add(beat)
        }
        if (kept.size < MIN_BEATS || kept.size * 2 < beats.size) return null
        val template = pointwise(kept, length, 0.2)

        val score = pWaveScore(kept, template, pre, rateHz)
        val found = delineate(template, pre, rr, rateHz, score >= MIN_P_WAVE_SCORE_FOR_PR)
        fun span(a: Int?, b: Int?, low: Double, high: Double): Double? {
            if (a == null || b == null) return null
            val ms = (b - a).toDouble() * 1000.0 / rateHz
            return if (ms >= low && ms <= high) ms else null
        }
        val pr = span(found.pOnset, found.qrsOnset, 60.0, 400.0)
        val qrs = span(found.qrsOnset, found.qrsOffset, 40.0, 250.0)
        val qt = span(found.qrsOnset, found.tOffset, 180.0, 700.0)
        return EcgMorphology(
            template = template.asList(), rIndex = pre, rateHz = rateHz, beatsUsed = kept.size,
            beatsConsidered = beats.size, fiducials = found, prMs = pr, qrsMs = qrs, qtMs = qt,
            qtcBazettMs = qt?.let { it / sqrt(rr) }, qtcFridericiaMs = qt?.let { it / cubeRoot(rr) },
            pWaveScore = score,
        )
    }

    /** Two passes of a short moving average. */
    private fun smooth(x: DoubleArray, rateHz: Double): DoubleArray {
        val width = max(1, (rateHz * 0.012).toInt()) or 1
        return movingAverage(movingAverage(x, width), width)
    }

    /** Subtract the line through each beat's level just before its QRS. */
    private fun removeBaseline(x: DoubleArray, peaks: List<Int>, rateHz: Double): DoubleArray {
        val back = (rateHz * 0.100).toInt()
        val near = (rateHz * 0.060).toInt()
        val at = ArrayList<Int>()
        val level = ArrayList<Double>()
        for (r in peaks) {
            if (!(r - back >= 0 && r - near < x.size && r - near > r - back)) continue
            at.add(r - (back + near) / 2)
            level.add(median(x.copyOfRange(r - back, r - near)))
        }
        if (at.isEmpty()) return x
        val out = x.copyOf()
        var k = 0
        for (i in x.indices) {
            while (k + 1 < at.size && i >= at[k + 1]) k += 1
            var base = level[k]
            if (i > at[k] && k + 1 < at.size) {
                base += (level[k + 1] - level[k]) * (i - at[k]).toDouble() / (at[k + 1] - at[k]).toDouble()
            }
            out[i] = x[i] - base
        }
        return out
    }

    /** Per-position mean of the beats after dropping [trim] of the values at each end; 0.5 is the median. */
    private fun pointwise(beats: List<DoubleArray>, length: Int, trim: Double): DoubleArray {
        val out = DoubleArray(length)
        val n = beats.size
        val column = DoubleArray(n)
        var drop = (n.toDouble() * trim).toInt()
        if (drop * 2 >= n) drop = (n - 1) / 2
        for (i in 0 until length) {
            for (k in 0 until n) column[k] = beats[k][i]
            column.sort()
            var sum = 0.0
            for (k in drop until n - drop) sum += column[k]
            out[i] = sum / (n - 2 * drop).toDouble()
        }
        return out
    }

    /** Repeatability of the segment before the QRS (odd vs even beats) times its size against the QRS. */
    private fun pWaveScore(beats: List<DoubleArray>, template: DoubleArray, r: Int, rateHz: Double): Double {
        val from = max(0, r - (rateHz * 0.250).toInt())
        val to = r - (rateHz * 0.080).toInt()
        val qrsFrom = max(0, r - (rateHz * 0.060).toInt())
        val qrsTo = min(template.size, r + (rateHz * 0.080).toInt())
        if (to - from < 4 || qrsTo - qrsFrom < 4) return 0.0
        val odd = ArrayList<DoubleArray>()
        val even = ArrayList<DoubleArray>()
        for ((k, beat) in beats.withIndex()) {
            if (k % 2 == 0) even.add(beat) else odd.add(beat)
        }
        if (odd.isEmpty() || even.isEmpty()) return 0.0
        val a = detrend(pointwise(odd, template.size, 0.2).copyOfRange(from, to))
        val b = detrend(pointwise(even, template.size, 0.2).copyOfRange(from, to))
        val whole = detrend(template.copyOfRange(from, to))
        val repeatability = correlation(a, b, 0, a.size)
        val qrsHeight = peakToPeak(template.copyOfRange(qrsFrom, qrsTo))
        if (qrsHeight <= 0) return 0.0
        val ratio = peakToPeak(whole) / qrsHeight
        val size = clamp((ratio - SIZE_FLOOR) / (SIZE_FULL - SIZE_FLOOR))
        return clamp((repeatability - 0.5) / 0.4) * size
    }

    private fun delineate(
        x: DoubleArray,
        r: Int,
        rrSeconds: Double,
        rateHz: Double,
        wantsP: Boolean,
    ): EcgMorphology.Fiducials {
        val n = x.size
        val slope = derivative(x, max(1, (rateHz * 0.004).toInt()))
        val near = (rateHz * 0.060).toInt()
        val quiet = max(2, (rateHz * 0.020).toInt())
        val up = strongest(slope, max(0, r - near), r + 1)
        val down = strongest(slope, r, min(n, r + near + 1))
        val steepest = max(abs(slope[up]), abs(slope[down]))
        var qrsOnset: Int? = null
        var qrsOffset: Int? = null
        if (steepest > 0) {
            // A noisy average may never get as flat as the strict threshold: relax it only then.
            for (relax in doubleArrayOf(1.0, 2.0)) {
                if (qrsOnset != null) break
                qrsOnset = settle(slope, up, -1, max(0, r - (rateHz * 0.140).toInt()), relax * ONSET_FRACTION * steepest, quiet)
            }
            for (relax in doubleArrayOf(1.0, 2.0)) {
                if (qrsOffset != null) break
                qrsOffset = settle(slope, down, 1, min(n - 1, r + (rateHz * 0.170).toInt()),
                    relax * OFFSET_FRACTION * steepest, quiet)
            }
        }
        val on = qrsOnset
            ?: return EcgMorphology.Fiducials(null, null, null, null, qrsOffset, null, null)
        val isoFrom = max(0, on - (rateHz * 0.016).toInt())
        var iso = 0.0
        for (i in isoFrom..on) iso += x[i]
        iso /= (on - isoFrom + 1).toDouble()

        var tPeak: Int? = null
        var tOffset: Int? = null
        val off = qrsOffset
        if (off != null) {
            val wide = movingAverage(x, max(1, (rateHz * 0.040).toInt()) or 1)
            val lo = off + (rateHz * 0.060).toInt()
            val hi = min(n - 1, r + (rateHz * min(MAX_POST_SECONDS, 0.65 * rrSeconds)).toInt())
            if (hi - lo > (rateHz * 0.040).toInt()) {
                var peak = lo
                for (i in lo..hi) if (abs(wide[i] - iso) > abs(wide[peak] - iso)) peak = i
                // A maximum at either end of the search is the shoulder of something else, not a T wave.
                if (peak > lo && peak < hi) {
                    tPeak = peak
                    tOffset = tangentCrossing(
                        wide, peak, min(n - 1, peak + (rateHz * 0.160).toInt()),
                        iso - T_OVERSHOOT * (wide[peak] - iso), rateHz, n - 1,
                    )
                }
            }
        }

        var pOnset: Int? = null
        var pPeak: Int? = null
        var pOffset: Int? = null
        if (wantsP) {
            var lo = max(0, r - (rateHz * 0.320).toInt())
            // At a fast rate the previous beat's T wave reaches into the search: start after where it ends.
            val end = tOffset
            if (end != null) lo = max(lo, min(end - (rrSeconds * rateHz).toInt(), on - (rateHz * 0.100).toInt()))
            val hi = on - (rateHz * 0.030).toInt()
            if (hi - lo > (rateHz * 0.060).toInt()) {
                val wide = movingAverage(x, max(1, (rateHz * 0.020).toInt()) or 1)
                // Measured against the line joining the window ends, so a sloping segment is not a wave.
                var peak = lo
                var best = 0.0
                for (i in lo..hi) {
                    val line = wide[lo] + (wide[hi] - wide[lo]) * (i - lo).toDouble() / (hi - lo).toDouble()
                    if (abs(wide[i] - line) > best) {
                        best = abs(wide[i] - line)
                        peak = i
                    }
                }
                if (peak > lo && peak < hi) {
                    pPeak = peak
                    val pSlope = derivative(wide, max(1, (rateHz * 0.004).toInt()))
                    val rise = strongest(pSlope, max(lo, peak - (rateHz * 0.060).toInt()), peak + 1)
                    val fall = strongest(pSlope, peak, min(on, peak + (rateHz * 0.060).toInt()) + 1)
                    pOnset = settle(pSlope, rise, -1, max(0, peak - (rateHz * 0.120).toInt()),
                        P_FRACTION * abs(pSlope[rise]), quiet)
                    pOffset = settle(pSlope, fall, 1, on, P_FRACTION * abs(pSlope[fall]), quiet)
                }
            }
        }
        return EcgMorphology.Fiducials(pOnset, pPeak, pOffset, on, qrsOffset, tPeak, tOffset)
    }

    /** Walking from [from] towards [limit], the first point that starts [run] flat samples. */
    private fun settle(slope: DoubleArray, from: Int, step: Int, limit: Int, below: Double, run: Int): Int? {
        var i = from
        var count = 0
        while (if (step < 0) i >= limit else i <= limit) {
            if (abs(slope[i]) <= below) {
                count += 1
                if (count >= run) return i - step * (run - 1)
            } else {
                count = 0
            }
            i += step
        }
        return null
    }

    /** Where the tangent at the steepest point of a wave's falling limb meets [level]. */
    private fun tangentCrossing(
        x: DoubleArray,
        from: Int,
        to: Int,
        level: Double,
        rateHz: Double,
        limit: Int,
    ): Int? {
        val slope = derivative(x, max(1, (rateHz * 0.008).toInt()))
        val falling = if (x[from] >= level) -1.0 else 1.0
        var at = from
        for (i in from..to) if (falling * slope[i] > falling * slope[at]) at = i
        if (falling * slope[at] <= 0) return null
        val crossing = at.toDouble() + (level - x[at]) / slope[at]
        if (!crossing.isFinite() || crossing < at.toDouble() || crossing > limit.toDouble()) return null
        return (crossing + 0.5).toInt()
    }

    private fun derivative(x: DoubleArray, step: Int): DoubleArray {
        val n = x.size
        val out = DoubleArray(n)
        if (n <= 2 * step) return out
        for (i in step until n - step) out[i] = (x[i + step] - x[i - step]) / (2 * step).toDouble()
        return out
    }

    /** Index in `from until to` of the largest magnitude. */
    private fun strongest(x: DoubleArray, from: Int, to: Int): Int {
        var at = from
        for (i in from until to) if (abs(x[i]) > abs(x[at])) at = i
        return at
    }

    private fun detrend(x: DoubleArray): DoubleArray {
        val n = x.size
        if (n < 2) return x
        val meanI = (n - 1).toDouble() / 2.0
        var meanX = 0.0
        for (v in x) meanX += v
        meanX /= n.toDouble()
        var num = 0.0
        var den = 0.0
        for (i in 0 until n) {
            val di = i.toDouble() - meanI
            num += di * (x[i] - meanX)
            den += di * di
        }
        val slope = num / den
        return DoubleArray(n) { x[it] - meanX - slope * (it.toDouble() - meanI) }
    }

    /** Pearson correlation over `from until to`; 0 when either side is flat. */
    private fun correlation(a: DoubleArray, b: DoubleArray, from: Int, to: Int): Double {
        val n = (to - from).toDouble()
        if (to - from < 2) return 0.0
        var ma = 0.0
        var mb = 0.0
        for (i in from until to) {
            ma += a[i]
            mb += b[i]
        }
        ma /= n
        mb /= n
        var ab = 0.0
        var aa = 0.0
        var bb = 0.0
        for (i in from until to) {
            ab += (a[i] - ma) * (b[i] - mb)
            aa += (a[i] - ma) * (a[i] - ma)
            bb += (b[i] - mb) * (b[i] - mb)
        }
        val den = sqrt(aa * bb)
        return if (den > 0) ab / den else 0.0
    }

    private fun peakToPeak(x: DoubleArray): Double {
        var low = x[0]
        var high = x[0]
        for (v in x) {
            if (v < low) low = v
            if (v > high) high = v
        }
        return high - low
    }

    private fun clamp(v: Double): Double = min(1.0, max(0.0, v))

    /** Newton's method with a fixed number of steps, so both platforms round the same way. */
    fun cubeRoot(v: Double): Double {
        if (v <= 0) return 0.0
        var y = if (v < 1) 1.0 else v
        repeat(40) { y = (2.0 * y + v / (y * y)) / 3.0 }
        return y
    }

    /** Centred moving average; the window is truncated at both ends. */
    private fun movingAverage(x: DoubleArray, width: Int): DoubleArray {
        val n = x.size
        val prefix = DoubleArray(n + 1)
        for (i in 0 until n) prefix[i + 1] = prefix[i] + x[i]
        val half = width / 2
        val out = DoubleArray(n)
        for (i in 0 until n) {
            val lo = max(0, i - half)
            val hi = min(n, i + half + 1)
            out[i] = (prefix[hi] - prefix[lo]) / (hi - lo).toDouble()
        }
        return out
    }

    private fun median(x: DoubleArray): Double {
        if (x.isEmpty()) return 0.0
        val s = x.sortedArray()
        val m = s.size / 2
        return if (s.size % 2 == 1) s[m] else (s[m - 1] + s[m]) / 2.0
    }
}
