package com.noop.analytics

import com.noop.data.GravitySample
import com.noop.data.HrSample
import com.noop.data.RrInterval
import kotlin.math.abs
import kotlin.math.ceil
import kotlin.math.cos
import kotlin.math.exp
import kotlin.math.floor
import kotlin.math.ln
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToLong
import kotlin.math.sin

/**
 * Respiratory rate (breaths/min) from R-R intervals (respiratory sinus arrhythmia), for straps whose
 * wire carries no respiration channel (WHOOP 5.0/MG v18). Byte-parity twin of Swift
 * `RespRateEstimator`, whose doc comment states the method and why Lomb-Scargle: beat series are
 * unevenly sampled and 5.0/MG history arrives in short bursts, so nothing is interpolated or stitched.
 *
 * Bursts are cut where the wall clock outruns the beats (over-counted ones are dropped, and too many
 * of them void the estimate), split into
 * ~60 s chunks, each chunk fitted over 0.10-0.42 Hz and combined by power inside a 5-minute window. A
 * window counts only when its peak is inside the band, unlikely to be noise, concentrated, and in
 * 8-25 bpm. Slow windows are dropped when sub-band peaks show a Mayer-wave tail, and too small an
 * accepted share gives no value. The result is the quality-weighted median of the accepted windows.
 * Banked streams are refused (#882/#883). A narrow non-breathing oscillation centred inside the band
 * (about 0.135 Hz and up) cannot be told from slow breathing by beat timing alone.
 */
object RespRateEstimator {

    private const val windowS = 300L
    private const val chunkS = 60.0
    private const val minChunkSpanS = 25.0
    private const val minChunkBeats = 20
    private const val minWindowBeats = 45
    private const val minWindowSpanS = 50.0
    private const val maxAdvanceMs = 3_000
    private const val burstOverrunRatio = 1.05
    private const val burstOverrunSlackS = 2.0
    private const val maxOverCountedShare = 0.25
    private const val ectopicFraction = 0.3
    private const val ectopicFloor = 0.12
    private const val ectopicSpread = 4.0
    private const val ectopicSpreadBeats = 15
    private const val fLowHz = 0.10
    private const val fStepHz = 0.002
    private const val fCount = 161
    private const val lobeSteps = 10
    private const val minQuality = 0.3
    private const val maxFalseAlarm = 1e-5
    private const val belowBandBpm = 7.9
    private const val slowRateBpm = 10.0
    private const val slowPerBelow = 2
    private const val minAcceptedFraction = 0.1
    private const val quietHrMarginBpm = 10.0
    private const val quietHrFloorPercentile = 5.0
    private const val quietStillFraction = 0.9
    private const val quietMinGravitySamples = 30
    private const val quietMinGravityMinutes = 4

    /** Where a day's value came from. [raw] is logged. */
    enum class Source(val raw: String) { VENDOR("vendor"), SLEEP("sleep"), QUIET("quiet") }

    /** A day's (or range set's) estimate plus the counts that explain it. */
    data class Estimate(
        /** Breaths/min rounded to 0.01, or null when nothing qualified. */
        val rateBpm: Double?,
        val source: Source,
        val windowsAccepted: Int = 0,
        val windowsRejected: Int = 0,
        /** Median quality of the accepted windows, or null. */
        val quality: Double? = null,
        /** Ranges refused by the beat-accuracy (banked stream) gate. */
        val bankedRanges: Int = 0,
    )

    private class Chunk(
        val startS: Double,
        val t: DoubleArray,
        val y: DoubleArray,
        val sumSq: Double,
        val spanS: Double,
    )

    /** Estimate over inclusive `[start, end]` ranges (unix seconds), pooling every accepted window. */
    fun estimate(rr: List<RrInterval>, ranges: List<Pair<Long, Long>>, source: Source): Estimate {
        val sorted = rr.sortedBy { it.ts }
        val accepted = ArrayList<Pair<Double, Double>>() // rate to quality
        var rejected = 0
        var banked = 0
        var analysed = 0
        var below = 0
        val tally = IntArray(2) // beats, beats in over-counted bursts
        for ((start, end) in ranges) {
            if (end <= start) continue
            val rows = slice(sorted, start, end)
            if (rows.isEmpty()) continue
            val inRange = rows.filter { isInRange(it) }
            if (inRange.size >= 30) {
                val fraction = HrvAnalyzer.beatAccurateFraction(
                    inRange.map { it.ts }, inRange.map { it.rrMs.toDouble() },
                )
                if (!HrvAnalyzer.beatValuesAreTrustworthy(fraction)) {
                    banked += 1
                    continue
                }
            }
            val byWindow = HashMap<Long, MutableList<Chunk>>()
            for (c in chunks(rows, tally)) {
                val index = floor((c.startS - start.toDouble()) / windowS.toDouble()).toLong()
                byWindow.getOrPut(index) { ArrayList() }.add(c)
            }
            // Every window that held R-R counts, so "rejected" also covers windows too thin to chunk.
            val seen = rows.mapTo(HashSet()) { (it.ts - start) / windowS }
            var acceptedHere = 0
            for (index in byWindow.keys.sorted()) {
                val w = analyzeWindow(byWindow.getValue(index)) ?: continue
                analysed += 1
                if (w.second <= 0) continue
                if (w.first in SleepStager.respPlausibleRangeBpm) {
                    accepted.add(w)
                    acceptedHere += 1
                } else if (w.first < belowBandBpm) {
                    below += 1
                }
            }
            rejected += max(0, seen.size - acceptedHere)
        }
        val found = accepted.size
        if (below > 0 && accepted.count { it.first < slowRateBpm } <= slowPerBelow * below) {
            accepted.removeAll { it.first < slowRateBpm }
        }
        if (accepted.size < minAcceptedFraction * analysed || tally[1] > maxOverCountedShare * tally[0]) {
            accepted.clear()
        }
        rejected += found - accepted.size
        val rate = weightedMedian(accepted)
        return Estimate(
            rateBpm = rate?.let { (it * 100.0).roundToLong() / 100.0 },
            source = source,
            windowsAccepted = accepted.size,
            windowsRejected = rejected,
            quality = if (accepted.isEmpty()) null else HrvAnalyzer.median(accepted.map { it.second }),
            bankedRanges = banked,
        )
    }

    /**
     * The day's quiet windows, used only when the day has NO sleep session: 5-minute tiles from local
     * midnight that are gravity-still across at least 4 of their minutes, at a median HR within 10 bpm of the day's 5th-percentile HR, and
     * clear of detected workouts and off-wrist intervals. A tile without HR or enough gravity is left out.
     */
    fun quietRanges(
        dayStart: Long,
        hr: List<HrSample>,
        gravity: List<GravitySample>,
        workouts: List<Pair<Long, Long>>,
        wristOff: List<Pair<Long, Long>>,
    ): List<Pair<Long, Long>> {
        val dayEnd = dayStart + 86_400L
        val hrByTile = HashMap<Long, MutableList<Double>>()
        val all = ArrayList<Double>()
        for (s in hr) {
            if (s.ts < dayStart || s.ts >= dayEnd) continue
            hrByTile.getOrPut((s.ts - dayStart) / windowS) { ArrayList() }.add(s.bpm.toDouble())
            all.add(s.bpm.toDouble())
        }
        if (all.isEmpty()) return emptyList()
        all.sort()
        val rank = max(1, ceil(quietHrFloorPercentile / 100.0 * all.size).toInt())
        val ceiling = all[rank - 1] + quietHrMarginBpm

        val grav = gravity.filter { it.ts >= dayStart && it.ts < dayEnd }.sortedBy { it.ts }
        val deltas = SleepStager.gravityDeltas(grav)
        val total = HashMap<Long, Int>()
        val still = HashMap<Long, Int>()
        val minutes = HashMap<Long, MutableSet<Long>>()
        for ((i, g) in grav.withIndex()) {
            val tile = (g.ts - dayStart) / windowS
            total[tile] = (total[tile] ?: 0) + 1
            minutes.getOrPut(tile) { HashSet() }.add((g.ts - dayStart) % windowS / 60)
            if (deltas[i] < SleepStager.gravityStillThresholdG) still[tile] = (still[tile] ?: 0) + 1
        }

        val out = ArrayList<Pair<Long, Long>>()
        for (tile in hrByTile.keys.sorted()) {
            val n = total[tile] ?: 0
            if (n < quietMinGravitySamples || (minutes[tile]?.size ?: 0) < quietMinGravityMinutes) continue
            if ((still[tile] ?: 0).toDouble() / n < quietStillFraction) continue
            if (HrvAnalyzer.median(hrByTile.getValue(tile)) > ceiling) continue
            val start = dayStart + tile * windowS
            val end = start + windowS - 1
            if (workouts.any { it.first <= end && start <= it.second }) continue
            if (wristOff.any { it.first <= end && start < it.second }) continue
            out.add(start to end)
        }
        return out
    }

    private fun isInRange(r: RrInterval): Boolean =
        r.rrMs >= HrvAnalyzer.RR_MIN_MS && r.rrMs <= HrvAnalyzer.RR_MAX_MS

    /** Rows with `from <= ts <= to` from a ts-sorted list. */
    private fun slice(sorted: List<RrInterval>, from: Long, to: Long): List<RrInterval> {
        var lo = 0
        var hi = sorted.size
        while (lo < hi) {
            val mid = (lo + hi) / 2
            if (sorted[mid].ts < from) lo = mid + 1 else hi = mid
        }
        var end = lo
        while (end < sorted.size && sorted[end].ts <= to) end++
        return sorted.subList(lo, end)
    }

    /** Split ts-sorted rows into contiguous bursts and cut each into detrended chunks. */
    private fun chunks(rows: List<RrInterval>, tally: IntArray): List<Chunk> {
        val out = ArrayList<Chunk>()
        val times = ArrayList<Double>()
        val values = ArrayList<Double>()
        var anchor = 0L
        var elapsed = 0.0
        var prevTs = 0L
        var open = false
        for (r in rows) {
            if (r.rrMs <= 0 || r.rrMs > maxAdvanceMs) continue
            val s = r.rrMs / 1000.0
            if (open) {
                val stepOverrun = (r.ts - prevTs).toDouble() - s
                val drift = (r.ts - anchor).toDouble() - (elapsed + s)
                if (stepOverrun > SleepStager.rsaGapToleranceS || drift > SleepStager.rsaGapToleranceS) {
                    appendChunks(times, values, anchor, elapsed, (prevTs - anchor).toDouble(), tally, out)
                    times.clear()
                    values.clear()
                    open = false
                }
            }
            if (!open) {
                anchor = r.ts
                elapsed = 0.0
                open = true
            } else {
                elapsed += s
            }
            prevTs = r.ts
            if (isInRange(r)) {
                times.add(elapsed)
                values.add(r.rrMs.toDouble())
            }
        }
        appendChunks(times, values, anchor, elapsed, (prevTs - anchor).toDouble(), tally, out)
        return out
    }

    private fun appendChunks(
        times: List<Double>, values: List<Double>, anchor: Long, beatS: Double, wallS: Double,
        tally: IntArray, out: MutableList<Chunk>,
    ) {
        // Duplicated or invented intervals stretch the beat clock and drag the rate down.
        tally[0] += values.size
        if (beatS > wallS * burstOverrunRatio + burstOverrunSlackS) {
            tally[1] += values.size
            return
        }
        // Drop ectopic beats against their 5-beat local median.
        val departure = ArrayList<Double>()
        for (i in values.indices) {
            val local = HrvAnalyzer.median(values.subList(max(0, i - 2), min(values.size - 1, i + 2) + 1))
            departure.add(abs(values[i] - local) / local)
        }
        val t = ArrayList<Double>()
        val v = ArrayList<Double>()
        for (i in values.indices) {
            val spread = HrvAnalyzer.median(
                departure.subList(max(0, i - ectopicSpreadBeats), min(values.size - 1, i + ectopicSpreadBeats) + 1),
            )
            if (departure[i] <= min(ectopicFraction, max(ectopicFloor, ectopicSpread * spread))) {
                t.add(times[i])
                v.add(values[i])
            }
        }
        if (t.size < minChunkBeats) return
        val first = t[0]
        val span = t[t.size - 1] - first
        if (span < minChunkSpanS) return
        val parts = max(1, (span / chunkS).toInt())
        val length = span / parts
        var i = 0
        for (p in 0 until parts) {
            var j = i
            while (j < t.size && (p == parts - 1 || t[j] - first < (p + 1) * length)) j++
            if (j - i >= minChunkBeats && t[j - 1] - t[i] >= minChunkSpanS) {
                val t0 = t[i]
                val ct = DoubleArray(j - i) { t[i + it] - t0 }
                val cv = DoubleArray(j - i) { v[i + it] }
                val n = ct.size.toDouble()
                var meanT = 0.0
                var meanV = 0.0
                for (k in ct.indices) {
                    meanT += ct[k]
                    meanV += cv[k]
                }
                meanT /= n
                meanV /= n
                var stt = 0.0
                var stv = 0.0
                for (k in ct.indices) {
                    stt += (ct[k] - meanT) * (ct[k] - meanT)
                    stv += (ct[k] - meanT) * (cv[k] - meanV)
                }
                val slope = if (stt > 0) stv / stt else 0.0
                val y = DoubleArray(ct.size)
                var sumSq = 0.0
                for (k in ct.indices) {
                    y[k] = cv[k] - meanV - slope * (ct[k] - meanT)
                    sumSq += y[k] * y[k]
                }
                if (sumSq > 1e-6) out.add(Chunk(anchor + t0, ct, y, sumSq, ct[ct.size - 1]))
            }
            i = j
        }
    }

    /** Fraction of the chunk's variance a least-squares sinusoid at [hz] explains, in [0, 1]. */
    private fun power(c: Chunk, hz: Double): Double {
        val w = 2.0 * Math.PI * hz
        var yc = 0.0
        var ys = 0.0
        var cc = 0.0
        var ss = 0.0
        var cs = 0.0
        var sc = 0.0
        var sn = 0.0
        for (k in c.t.indices) {
            val cosv = cos(w * c.t[k])
            val sinv = sin(w * c.t[k])
            yc += c.y[k] * cosv
            ys += c.y[k] * sinv
            cc += cosv * cosv
            ss += sinv * sinv
            cs += cosv * sinv
            sc += cosv
            sn += sinv
        }
        // Floating-mean form: the sinusoid is fitted together with its own offset.
        val n = c.t.size.toDouble()
        cc -= sc * sc / n
        ss -= sn * sn / n
        cs -= sc * sn / n
        val det = cc * ss - cs * cs
        if (det <= 1e-9) return 0.0
        val p = (ss * yc * yc - 2.0 * cs * yc * ys + cc * ys * ys) / det / c.sumSq
        return min(max(p, 0.0), 1.0)
    }

    /**
     * Rate to quality. Null when the window holds too little data to analyse; quality 0 when no peak
     * qualifies. The rate may lie outside the plausible band: the caller gates it.
     */
    private fun analyzeWindow(chunks: List<Chunk>): Pair<Double, Double>? {
        var beats = 0
        var span = 0.0
        var longest = 0.0
        for (c in chunks) {
            beats += c.t.size
            span += c.spanS
            longest = max(longest, c.spanS)
        }
        if (beats < minWindowBeats || span < minWindowSpanS) return null
        val none = 0.0 to 0.0

        val spectrum = DoubleArray(fCount)
        val perChunk = ArrayList<DoubleArray>()
        for (c in chunks) {
            val p = DoubleArray(fCount)
            for (k in 0 until fCount) {
                p[k] = power(c, fLowHz + k * fStepHz)
                spectrum[k] += p[k] * c.t.size / beats
            }
            perChunk.add(p)
        }
        var peak = 0
        var total = 0.0
        for (k in 0 until fCount) {
            total += spectrum[k]
            if (spectrum[k] > spectrum[peak]) peak = k
        }
        // An edge maximum is the slope of something outside the band, not a breathing peak. The low
        // edge is still evaluated: it is evidence of a slow wave under the band.
        if (peak == fCount - 1 || total <= 0) return none

        var lobe = 0.0
        for (k in max(0, peak - lobeSteps)..min(fCount - 1, peak + lobeSteps)) lobe += spectrum[k]
        val quality = lobe / total
        if (quality < minQuality) return none

        // For white noise each chunk's statistic is Exp(1), so their sum is Gamma(chunks).
        var z = 0.0
        for ((i, c) in chunks.withIndex()) {
            z += -((c.t.size - 4) / 2.0) * ln(max(1.0 - perChunk[i][peak], 1e-12))
        }
        var term = 1.0
        var series = 1.0
        for (j in 1 until max(1, chunks.size)) {
            term *= z / j
            series += term
        }
        val trials = max(1.0, (fCount - 1) * fStepHz * longest)
        if (trials * exp(-z) * series > maxFalseAlarm) return none
        if (peak == 0) return fLowHz * 60.0 to quality

        // Parabolic refinement between grid points.
        val a = spectrum[peak - 1]
        val b = spectrum[peak]
        val d = spectrum[peak + 1]
        val curve = a - 2.0 * b + d
        val shift = if (curve < 0) 0.5 * (a - d) / curve else 0.0
        val rate = (fLowHz + (peak + shift) * fStepHz) * 60.0
        return rate to quality
    }

    fun weightedMedian(windows: List<Pair<Double, Double>>): Double? {
        if (windows.isEmpty()) return null
        val sorted = windows.sortedWith(compareBy<Pair<Double, Double>> { it.first }.thenBy { it.second })
        var total = 0.0
        for (w in sorted) total += w.second
        val half = total / 2.0
        var acc = 0.0
        for ((i, w) in sorted.withIndex()) {
            acc += w.second
            if (abs(acc - half) <= 1e-9 && i + 1 < sorted.size) return (w.first + sorted[i + 1].first) / 2.0
            if (acc >= half) return w.first
        }
        return sorted[sorted.size - 1].first
    }
}
