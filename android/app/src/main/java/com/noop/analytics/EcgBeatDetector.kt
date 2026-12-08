package com.noop.analytics

/*
 * R-peak detection (Pan-Tompkins style): band-pass, derivative, squaring, moving-window integration,
 * adaptive signal/noise thresholds, a refractory period, T-wave rejection and search-back.
 *
 * Only + - * / on Double in a fixed order and no trigonometry, so this and the Swift
 * `EcgBeatDetector.swift` produce identical output. Change both together.
 *
 * Not a medical measurement. It finds the sharpest deflection per beat in an uncalibrated signal.
 */

/** Beats found in one contiguous run of samples. Swift twin: `EcgBeats`. */
data class EcgBeats(
    /** Sample index of each R peak, ascending. */
    val peaks: List<Int>,
    /** 0..1 per peak: how far its integrated energy stood above the noise level. */
    val confidences: List<Double>,
    /** Interval between neighbouring peaks in milliseconds; one fewer than [peaks]. */
    val rrMs: List<Double>,
) {
    companion object {
        val EMPTY = EcgBeats(emptyList(), emptyList(), emptyList())
    }
}

object EcgBeatDetector {
    /** Below this the QRS complex is too coarsely sampled to locate. */
    const val MIN_RATE_HZ = 50.0

    fun detect(samples: DoubleArray, rateHz: Double): EcgBeats {
        val n = samples.size
        if (!(rateHz >= MIN_RATE_HZ) || rateHz.isInfinite() || n.toDouble() < rateHz * 2.0) return EcgBeats.EMPTY

        val lowWidth = odd((rateHz * 0.030).toInt())
        val highWidth = odd((rateHz * 0.160).toInt())
        val smoothed = movingAverage(samples, lowWidth)
        val baseline = movingAverage(smoothed, highWidth)
        val band = DoubleArray(n) { smoothed[it] - baseline[it] }

        val step = maxOf(1, (rateHz * 0.005).toInt())
        val slope = DoubleArray(n)
        val energy = DoubleArray(n)
        if (n > 4 * step) {
            for (i in 2 * step until n - 2 * step) {
                val d = (2.0 * band[i + 2 * step] + band[i + step] - band[i - step] - 2.0 * band[i - 2 * step]) / 8.0
                slope[i] = if (d < 0) -d else d
                energy[i] = d * d
            }
        }
        val integrated = movingAverage(energy, odd((rateHz * 0.150).toInt()))

        val refractory = maxOf(1, (rateHz * 0.200).toInt())
        val candidates = localMaxima(integrated, refractory)
        if (candidates.isEmpty()) return EcgBeats.EMPTY

        // Learned from the whole run, one maximum per second, so a settling artefact at the start does
        // not set the scale for everything after it.
        val second = maxOf(1, rateHz.toInt())
        val maxima = ArrayList<Double>()
        var at = 0
        while (at < n) {
            var best = 0.0
            for (i in at until minOf(n, at + second)) if (integrated[i] > best) best = integrated[i]
            maxima.add(best)
            at += second
        }
        var spk = median(maxima.toDoubleArray()) * 0.6
        var npk = median(integrated)
        if (spk <= npk) spk = npk * 2.0
        if (spk <= 0) return EcgBeats.EMPTY

        val tWindow = (rateHz * 0.360).toInt()
        val slopeHalf = maxOf(1, (rateHz * 0.075).toInt())
        val beats = ArrayList<Candidate>()
        val confidence = ArrayList<Double>()
        val skipped = ArrayList<Candidate>()
        val recentRR = ArrayList<Int>()
        var quietSince = 0

        fun threshold(): Double = npk + 0.25 * (spk - npk)
        fun confidenceOf(v: Double): Double {
            val span = spk - npk
            if (span <= 0) return 0.0
            return minOf(1.0, maxOf(0.0, (v - npk) / span))
        }
        fun maxSlope(index: Int): Double {
            var best = 0.0
            for (i in maxOf(0, index - slopeHalf)..minOf(n - 1, index + slopeHalf)) if (slope[i] > best) best = slope[i]
            return best
        }
        fun accept(c: Candidate, weight: Double) {
            beats.lastOrNull()?.let {
                recentRR.add(c.index - it.index)
                if (recentRR.size > 8) recentRR.removeAt(0)
            }
            confidence.add(confidenceOf(c.value))
            beats.add(c)
            spk = weight * c.value + (1.0 - weight) * spk
            quietSince = c.index
        }
        // A beat the threshold missed: the strongest skipped candidate in an over-long interval.
        fun searchBack(index: Int) {
            while (beats.isNotEmpty() && recentRR.isNotEmpty()) {
                val last = beats.last()
                var sum = 0
                for (rr in recentRR) sum += rr
                val average = sum.toDouble() / recentRR.size.toDouble()
                if ((index - last.index).toDouble() <= 1.66 * average) return
                var best: Candidate? = null
                for (c in skipped) {
                    if (c.index - last.index > refractory && index - c.index > refractory) {
                        val current = best
                        if (current == null || c.value > current.value) best = c
                    }
                }
                val found = best
                if (found == null || !(found.value > 0.5 * threshold())) return
                accept(found, 0.25)
                skipped.removeAll { it.index <= found.index }
            }
        }

        for (c in candidates) {
            if (c.value <= 0) continue
            searchBack(c.index)
            // Nothing for three seconds: the signal level was learned too high, so let it fall.
            if ((c.index - quietSince).toDouble() > rateHz * 3.0) {
                spk = maxOf(spk * 0.5, npk * 2.0)
                quietSince = c.index
            }
            var isBeat = c.value > threshold()
            val last = beats.lastOrNull()
            if (isBeat && last != null && c.index - last.index < tWindow &&
                maxSlope(c.index) < 0.5 * maxSlope(last.index)
            ) {
                isBeat = false
            }
            if (isBeat) {
                accept(c, 0.125)
                skipped.clear()
            } else {
                npk = 0.125 * c.value + 0.875 * npk
                skipped.add(c)
            }
        }
        searchBack(n - 1)
        if (beats.isEmpty()) return EcgBeats.EMPTY

        return refine(beats.map { it.index }, confidence, band, rateHz, refractory)
    }

    /** Move each beat onto the band-passed extremum, using the polarity the run mostly shows. */
    private fun refine(
        beats: List<Int>,
        confidences: List<Double>,
        band: DoubleArray,
        rateHz: Double,
        refractory: Int,
    ): EcgBeats {
        val n = band.size
        val half = maxOf(1, (rateHz * 0.100).toInt())
        var polarity = 0
        for (b in beats) {
            var best = 0.0
            for (i in maxOf(0, b - half)..minOf(n - 1, b + half)) {
                if ((if (band[i] < 0) -band[i] else band[i]) > (if (best < 0) -best else best)) best = band[i]
            }
            polarity += if (best < 0) -1 else 1
        }
        val sign = if (polarity < 0) -1.0 else 1.0
        val peaks = ArrayList<Int>()
        val conf = ArrayList<Double>()
        for ((k, b) in beats.withIndex()) {
            val lo = maxOf(0, b - half)
            var at = lo
            var best = sign * band[lo]
            for (i in lo..minOf(n - 1, b + half)) {
                if (sign * band[i] > best) {
                    best = sign * band[i]
                    at = i
                }
            }
            val last = peaks.lastOrNull()
            if (last != null && at - last <= refractory) {
                if (confidences[k] > conf[conf.size - 1]) {
                    peaks[peaks.size - 1] = at
                    conf[conf.size - 1] = confidences[k]
                }
                continue
            }
            peaks.add(at)
            conf.add(confidences[k])
        }
        val rr = ArrayList<Double>()
        for (i in 1 until peaks.size) rr.add((peaks[i] - peaks[i - 1]).toDouble() * 1000.0 / rateHz)
        return EcgBeats(peaks, conf, rr)
    }

    private fun odd(v: Int): Int = maxOf(1, v) or 1

    /** Centred moving average; the window is truncated at both ends. */
    private fun movingAverage(x: DoubleArray, width: Int): DoubleArray {
        val n = x.size
        val prefix = DoubleArray(n + 1)
        for (i in 0 until n) prefix[i + 1] = prefix[i] + x[i]
        val half = width / 2
        return DoubleArray(n) {
            val lo = maxOf(0, it - half)
            val hi = minOf(n, it + half + 1)
            (prefix[hi] - prefix[lo]) / (hi - lo).toDouble()
        }
    }

    /** Local maxima no closer than [minSeparation]; of two that are, the larger survives. */
    private fun localMaxima(x: DoubleArray, minSeparation: Int): List<Candidate> {
        val out = ArrayList<Candidate>()
        if (x.size < 3) return out
        for (i in 1 until x.size - 1) {
            if (!(x[i] > x[i - 1] && x[i] >= x[i + 1])) continue
            val last = out.lastOrNull()
            if (last != null && i - last.index < minSeparation) {
                if (x[i] > last.value) out[out.size - 1] = Candidate(i, x[i])
            } else {
                out.add(Candidate(i, x[i]))
            }
        }
        return out
    }

    private fun median(x: DoubleArray): Double {
        if (x.isEmpty()) return 0.0
        val s = x.sortedArray()
        val m = s.size / 2
        return if (s.size % 2 == 1) s[m] else (s[m - 1] + s[m]) / 2.0
    }

    private class Candidate(val index: Int, val value: Double)
}
