package com.noop.analytics

/*
 * Spot HRV from one ECG capture: the R-R intervals of a calibrated capture, which exist only inside its
 * usable stretches, through the same cleaning as every other HRV figure. A 60 s spot reading, not
 * comparable to overnight HRV, and not a medical measurement. Swift twin: `EcgHrv.swift`.
 */

object EcgHrv {
    /** Less usable signal than this is refused, however many beats it holds. */
    const val MIN_USABLE_SECONDS = 30.0

    enum class Refusal(val raw: String) {
        /** The capture has no accepted sample rate, so it has no time base. */
        UNCALIBRATED("uncalibrated"),
        TOO_LITTLE_SIGNAL("too_little_signal"),

        /** Fewer than [HrvAnalyzer.MIN_BEATS] intervals survived cleaning. */
        TOO_FEW_BEATS("too_few_beats"),

        /** Cleaning dropped more than the spot ceiling. */
        TOO_NOISY("too_noisy"),
    }

    /** [beats] is the count of clean intervals used. */
    data class Reading(
        val rmssd: Double,
        val sdnn: Double,
        val meanHr: Double,
        val beats: Int,
        val usableSeconds: Double,
    )

    sealed interface Outcome {
        data class Value(val reading: Reading) : Outcome
        data class Refused(val reason: Refusal) : Outcome
    }

    /** Swift twin: `EcgHrv.compute`. */
    fun compute(analysis: EcgCaptureAnalysis): Outcome =
        if (!analysis.calibration.isCalibrated) Outcome.Refused(Refusal.UNCALIBRATED)
        else fromIntervals(analysis.rrMs, analysis.rrFollows, analysis.usableSeconds)

    /**
     * `follows[i]` is true when `rrMs[i]` starts on the beat `rrMs[i - 1]` ended on. No successive
     * difference is taken across a break between two stretches.
     * Swift twin: `EcgHrv.fromIntervals`.
     */
    fun fromIntervals(rrMs: List<Double>, follows: List<Boolean>, usableSeconds: Double): Outcome {
        if (usableSeconds < MIN_USABLE_SECONDS) return Outcome.Refused(Refusal.TOO_LITTLE_SIGNAL)
        // A zero marks each break: the range filter removes it, and the gap-aware statistics then skip
        // the difference across it, as they do for any other removed beat.
        val series = ArrayList<Double>(rrMs.size)
        for ((i, interval) in rrMs.withIndex()) {
            if (i > 0 && follows.getOrNull(i) != true) series.add(0.0)
            series.add(interval)
        }
        val clean = HrvAnalyzer.cleanRRGapAware(series)
        if (clean.nn.size < HrvAnalyzer.MIN_BEATS) return Outcome.Refused(Refusal.TOO_FEW_BEATS)
        val rejected = 1.0 - clean.nn.size.toDouble() / rrMs.size.toDouble()
        if (rejected > HrvAnalyzer.DEFAULT_SPOT_MAX_REJECTED_FRACTION) return Outcome.Refused(Refusal.TOO_NOISY)
        val rmssd = HrvAnalyzer.rmssdGapAware(clean.nn, clean.contiguous)
        val sdnn = HrvAnalyzer.sdnnRaw(clean.nn)
        if (rmssd == null || sdnn == null) return Outcome.Refused(Refusal.TOO_FEW_BEATS)
        var sum = 0.0
        for (v in clean.nn) sum += v
        return Outcome.Value(
            Reading(rmssd, sdnn, 60000.0 / (sum / clean.nn.size.toDouble()), clean.nn.size, usableSeconds),
        )
    }
}
