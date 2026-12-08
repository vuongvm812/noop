package com.noop.analytics

import kotlin.math.floor
import kotlin.math.max
import kotlin.math.min
import kotlin.math.sqrt

/*
 * AFib-style rhythm classification of one ECG capture. A fork-only, owner-approved exception to upstream's
 * "no rhythm diagnosis" rule (docs/SCOPE.md). UNVALIDATED on the strap and not a medical device: it can miss
 * atrial fibrillation and can raise a false alarm. Swift twin: `EcgRhythmClassifier.swift`; only + - * / and
 * square roots in the same order, so both give identical output.
 */

enum class EcgRhythmClass(val wire: String) {
    POSSIBLE_AFIB("possibleAfib"),
    SINUS("sinus"),
    INCONCLUSIVE("inconclusive"),
    UNREADABLE("unreadable"),
}

/** Why a capture is inconclusive or unreadable. */
enum class EcgRhythmReason(val wire: String) {
    NONE("none"),
    UNCALIBRATED("uncalibrated"),
    TOO_SHORT("tooShort"),
    NOISY("noisy"),
    TOO_FEW_BEATS("tooFewBeats"),
    HEART_RATE("heartRate"),
    ECTOPY("ectopy"),
    UNCERTAIN("uncertain"),
    P_WAVES_SEEN("pWavesSeen"),
}

/** Irregularity of the intervals left after premature beats were removed. */
data class EcgRhythmFeatures(
    val beats: Int,
    val meanRrMs: Double,
    val nRmssd: Double,
    val cosEn: Double,
    val turningPointRatio: Double,
    val sd1sd2: Double,
    val diffEntropy: Double,
    val patternRatio: Double,
    val ectopicFraction: Double,
) {
    /** Model inputs, in the order of [EcgRhythmClassifier.WEIGHTS]. */
    val vector: List<Double>
        get() = listOf(nRmssd, cosEn, turningPointRatio, sd1sd2, diffEntropy, patternRatio, ectopicFraction)
}

data class EcgRhythmResult(
    val rhythm: EcgRhythmClass,
    /** 0..1, how strongly the model holds the stated class; 0 when it states none. */
    val confidence: Double,
    val reason: EcgRhythmReason,
    val features: EcgRhythmFeatures?,
    val modelVersion: String,
)

object EcgRhythmClassifier {
    const val BASE_MODEL_VERSION = "rr-1"
    const val MIN_USABLE_SECONDS = 30.0
    const val MIN_BEATS = 20
    const val MIN_HR = 40.0
    const val MAX_HR = 150.0
    const val MAX_IMPLAUSIBLE_FRACTION = 0.10
    const val MAX_ECTOPIC_FRACTION = 0.25
    /**
     * A non-AFib reading this irregular (`nRmssd` at least this) that also repeats every two or three beats
     * (`patternRatio` at most [PATTERNED_MAX_PATTERN_RATIO]) is a patterned rhythm and is not called.
     */
    const val PATTERNED_MIN_NRMSSD = 0.12
    const val PATTERNED_MAX_PATTERN_RATIO = 0.5
    const val P_WAVE_VETO = 0.8

    const val BIAS = -2.8963
    val WEIGHTS = listOf(2.2803, 3.2881, 2.0729, -0.4956, 8.5494, 0.0, 0.8818)
    const val AFIB_THRESHOLD = 0.7
    const val SINUS_THRESHOLD = 0.3
    const val ALERT_THRESHOLD = 0.9

    fun modelVersion(pWaveScore: Double?): String =
        if (pWaveScore == null) BASE_MODEL_VERSION else "$BASE_MODEL_VERSION+p"

    fun classify(
        stretches: List<List<Double>>,
        usableSeconds: Double,
        calibrated: Boolean,
        pWaveScore: Double? = null,
    ): EcgRhythmResult {
        val version = modelVersion(pWaveScore)
        fun refused(rhythm: EcgRhythmClass, reason: EcgRhythmReason, features: EcgRhythmFeatures? = null) =
            EcgRhythmResult(rhythm, 0.0, reason, features, version)
        if (!calibrated) return refused(EcgRhythmClass.UNREADABLE, EcgRhythmReason.UNCALIBRATED)
        if (usableSeconds < MIN_USABLE_SECONDS) return refused(EcgRhythmClass.UNREADABLE, EcgRhythmReason.TOO_SHORT)
        var total = 0
        var implausible = 0
        for (stretch in stretches) {
            for (rr in stretch) {
                total += 1
                if (!(rr >= 270 && rr <= 2000)) implausible += 1
            }
        }
        if (total == 0) return refused(EcgRhythmClass.UNREADABLE, EcgRhythmReason.TOO_FEW_BEATS)
        if (implausible.toDouble() / total.toDouble() > MAX_IMPLAUSIBLE_FRACTION) {
            return refused(EcgRhythmClass.UNREADABLE, EcgRhythmReason.NOISY)
        }
        val f = features(stretches) ?: return refused(EcgRhythmClass.UNREADABLE, EcgRhythmReason.TOO_FEW_BEATS)
        val hr = 60000.0 / f.meanRrMs
        if (hr < MIN_HR || hr > MAX_HR) return refused(EcgRhythmClass.INCONCLUSIVE, EcgRhythmReason.HEART_RATE, f)

        val p = probability(f)
        if (p >= AFIB_THRESHOLD) {
            if (pWaveScore != null && pWaveScore >= P_WAVE_VETO) {
                return refused(EcgRhythmClass.INCONCLUSIVE, EcgRhythmReason.P_WAVES_SEEN, f)
            }
            return EcgRhythmResult(EcgRhythmClass.POSSIBLE_AFIB, p, EcgRhythmReason.NONE, f, version)
        }
        val patterned = f.nRmssd >= PATTERNED_MIN_NRMSSD && f.patternRatio <= PATTERNED_MAX_PATTERN_RATIO
        if (f.ectopicFraction > MAX_ECTOPIC_FRACTION || patterned) {
            return refused(EcgRhythmClass.INCONCLUSIVE, EcgRhythmReason.ECTOPY, f)
        }
        if (p <= SINUS_THRESHOLD) {
            return EcgRhythmResult(EcgRhythmClass.SINUS, 1.0 - p, EcgRhythmReason.NONE, f, version)
        }
        return refused(EcgRhythmClass.INCONCLUSIVE, EcgRhythmReason.UNCERTAIN, f)
    }

    /** The model's probability for atrial fibrillation. */
    fun probability(features: EcgRhythmFeatures): Double {
        var z = BIAS
        val x = features.vector
        for (i in WEIGHTS.indices) z += WEIGHTS[i] * x[i]
        return 1.0 / (1.0 + exponential(-z))
    }

    /** Null when too few intervals are left to describe. */
    fun features(stretches: List<List<Double>>): EcgRhythmFeatures? {
        val inRange = ArrayList<List<Double>>()
        for (stretch in stretches) {
            var current = ArrayList<Double>()
            for (rr in stretch) {
                if (rr >= 270 && rr <= 2000) {
                    current.add(rr)
                } else if (current.isNotEmpty()) {
                    inRange.add(current)
                    current = ArrayList()
                }
            }
            if (current.isNotEmpty()) inRange.add(current)
        }
        var total = 0
        val series = ArrayList<List<Double>>()
        for (stretch in inRange) {
            total += stretch.size
            series.addAll(withoutPrematureBeats(stretch))
        }
        var n = 0
        var sum = 0.0
        for (s in series) {
            n += s.size
            for (rr in s) sum += rr
        }
        if (n < MIN_BEATS || total == 0) return null
        val mean = sum / n.toDouble()

        var squares = 0.0
        for (s in series) for (rr in s) squares += (rr - mean) * (rr - mean)
        var pairs = 0
        var diffSum = 0.0
        var diffSquares = 0.0
        val histogram = IntArray(DIFF_EDGES.size + 1)
        var turns = 0
        var interior = 0
        for (s in series) {
            if (s.size <= 1) continue
            for (i in 1 until s.size) {
                val d = s[i] - s[i - 1]
                pairs += 1
                diffSum += d
                diffSquares += d * d
                val relative = d / mean
                var bin = 0
                while (bin < DIFF_EDGES.size && relative >= DIFF_EDGES[bin]) bin += 1
                histogram[bin] += 1
            }
            if (s.size < 3) continue
            for (i in 1 until s.size - 1) {
                interior += 1
                if ((s[i] - s[i - 1]) * (s[i + 1] - s[i]) < 0) turns += 1
            }
        }
        if (pairs < MIN_BEATS / 2 || interior == 0) return null
        val rmssd = sqrt(diffSquares / pairs.toDouble())
        val diffMean = diffSum / pairs.toDouble()
        val sd1Square = max(0.0, diffSquares / pairs.toDouble() - diffMean * diffMean) / 2.0
        val sd2Square = max(0.0, 2.0 * squares / n.toDouble() - sd1Square)
        val sd1sd2 = if (sd2Square > 0) min(2.0, sqrt(sd1Square / sd2Square)) else 0.0

        var entropy = 0.0
        for (count in histogram) {
            if (count <= 0) continue
            val share = count.toDouble() / pairs.toDouble()
            entropy -= share * logarithm(share)
        }
        entropy /= logarithm(histogram.size.toDouble())

        var pattern = 1.0
        if (rmssd > 0) {
            for (lag in 2..3) {
                var count = 0
                var lagged = 0.0
                for (s in series) {
                    if (s.size <= lag) continue
                    for (i in lag until s.size) {
                        lagged += (s[i] - s[i - lag]) * (s[i] - s[i - lag])
                        count += 1
                    }
                }
                if (count > 0) {
                    val ratio = sqrt(lagged / count.toDouble()) / rmssd
                    if (lag == 2 || ratio < pattern) pattern = ratio
                }
            }
        }

        return EcgRhythmFeatures(
            beats = n, meanRrMs = mean, nRmssd = rmssd / mean,
            cosEn = coefficientOfSampleEntropy(series, mean),
            turningPointRatio = turns.toDouble() / interior.toDouble(), sd1sd2 = sd1sd2,
            diffEntropy = entropy, patternRatio = min(2.0, pattern),
            ectopicFraction = (total - n).toDouble() / total.toDouble(),
        )
    }

    private val DIFF_EDGES = doubleArrayOf(-0.20, -0.12, -0.07, -0.03, 0.03, 0.07, 0.12, 0.20)
    private const val NORMAL_BAND = 0.12
    private const val MAX_PREMATURE_RUN = 3
    private const val REFERENCE_HALF_WINDOW = 8

    /**
     * A stretch cut wherever a short burst of premature beats was removed: one to three intervals off the
     * local rhythm, at least one of them early, with the rhythm back after it (and before it, except at an edge
     * of the stretch, where only one side exists).
     */
    internal fun withoutPrematureBeats(rr: List<Double>): List<List<Double>> {
        val n = rr.size
        val normal = BooleanArray(n)
        val early = BooleanArray(n)
        for (i in 0 until n) {
            val lo = max(0, i - REFERENCE_HALF_WINDOW)
            val hi = min(n, i + REFERENCE_HALF_WINDOW + 1)
            val window = rr.subList(lo, hi).sorted()
            val m = window.size / 2
            val reference = if (window.size % 2 == 1) window[m] else (window[m - 1] + window[m]) / 2.0
            normal[i] = rr[i] >= reference * (1.0 - NORMAL_BAND) && rr[i] <= reference * (1.0 + NORMAL_BAND)
            early[i] = rr[i] < reference * (1.0 - NORMAL_BAND)
        }
        val out = ArrayList<List<Double>>()
        var current = ArrayList<Double>()
        var i = 0
        while (i < n) {
            if (normal[i]) {
                current.add(rr[i])
                i += 1
                continue
            }
            var end = i
            var anyEarly = false
            while (end < n && !normal[end]) {
                if (early[end]) anyEarly = true
                end += 1
            }
            if (anyEarly && end - i <= MAX_PREMATURE_RUN && (i > 0 || end < n)) {
                if (current.isNotEmpty()) out.add(current)
                current = ArrayList()
            } else {
                current.addAll(rr.subList(i, end))
            }
            i = end
        }
        if (current.isNotEmpty()) out.add(current)
        return out
    }

    private fun coefficientOfSampleEntropy(series: List<List<Double>>, meanRrMs: Double): Double {
        val first = ArrayList<Double>()
        val second = ArrayList<Double>()
        for (s in series) {
            for (i in 0 until s.size - 1) {
                first.add(s[i])
                second.add(s[i + 1])
            }
        }
        val n = first.size
        var tolerance = 30.0
        var single: Int
        var double: Int
        while (true) {
            single = 0
            double = 0
            for (i in 0 until n) {
                for (j in i + 1 until n) {
                    val a = first[i] - first[j]
                    if (a > tolerance || a < -tolerance) continue
                    single += 1
                    val b = second[i] - second[j]
                    if (b <= tolerance && b >= -tolerance) double += 1
                }
            }
            if (double >= 5 || tolerance >= 400) break
            tolerance += 10
        }
        val matches = max(1, double).toDouble() / max(1, single).toDouble()
        return -logarithm(matches) + logarithm(2.0 * tolerance) - logarithm(meanRrMs)
    }

    private const val LN2 = 0.6931471805599453

    /** Natural logarithm of a positive value, the same on every platform. */
    internal fun logarithm(x: Double): Double {
        if (!(x > 0)) return 0.0
        var m = x
        var k = 0
        while (m >= 1.4142135623730951) {
            m /= 2.0
            k += 1
        }
        while (m < 0.7071067811865476) {
            m *= 2.0
            k -= 1
        }
        val z = (m - 1.0) / (m + 1.0)
        val square = z * z
        var power = z
        var sum = z
        for (i in 1..12) {
            power *= square
            sum += power / (2 * i + 1).toDouble()
        }
        return 2.0 * sum + k.toDouble() * LN2
    }

    /** Exponential, the same on every platform; the argument is held to -40..40. */
    internal fun exponential(x: Double): Double {
        val bounded = min(40.0, max(-40.0, x))
        val k = floor(bounded / LN2 + 0.5)
        val r = bounded - k * LN2
        var term = 1.0
        var sum = 1.0
        for (i in 1..14) {
            term *= r / i.toDouble()
            sum += term
        }
        var steps = k.toInt()
        while (steps > 0) {
            sum *= 2.0
            steps -= 1
        }
        while (steps < 0) {
            sum /= 2.0
            steps += 1
        }
        return sum
    }
}
