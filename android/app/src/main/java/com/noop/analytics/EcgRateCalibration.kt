package com.noop.analytics

import com.noop.protocol.EcgRecord

/*
 * ECG sample-rate calibration. The strap states no sample rate (docs/PROTOCOL_ECG.md), so it is measured
 * per capture from the records' own clock and then checked against heart rate obtained another way. A rate
 * is accepted only when that check agrees. Swift twin: `EcgRateCalibration.swift`.
 */

enum class EcgRateStatus(val wire: String) {
    CALIBRATED("calibrated"),
    TOO_FEW_RECORDS("too_few_records"),
    IRREGULAR_TIMING("irregular_timing"),
    NO_REFERENCE("no_reference"),
    REFERENCES_DISAGREE("references_disagree"),
    TOO_FEW_BEATS("too_few_beats"),
    BEATS_DISAGREE("beats_disagree"),
}

/** What the record clock alone says. */
data class EcgTimingEstimate(val rateHz: Double, val confidence: Double, val residualSeconds: Double)

data class EcgRateCalibration(
    val status: EcgRateStatus,
    /** Null unless [status] is CALIBRATED. */
    val rateHz: Double?,
    /** 0..1; 0 when uncalibrated. */
    val confidence: Double,
    val timingRateHz: Double?,
    val waveformHr: Double?,
    val strapHr: Double?,
    val rrHr: Double?,
) {
    val isCalibrated: Boolean get() = status == EcgRateStatus.CALIBRATED
}

object EcgRateCalibrator {
    /** Largest relative disagreement between two heart rates that still counts as agreement. */
    const val HR_TOLERANCE = 0.10
    const val MIN_RR_BEATS = 8
    const val MIN_WAVEFORM_INTERVALS = 5
    private const val MAX_RECORD_STEP_SECONDS = 5.0
    private const val MAX_RESIDUAL_SECONDS = 0.5

    private val ORDER = Comparator<EcgRecord> { a, b ->
        if (a.time != b.time) a.time.compareTo(b.time) else a.sequence.compareTo(b.sequence)
    }

    /** Records in clock order, split wherever one does not follow its predecessor. */
    fun runs(records: List<EcgRecord>): List<List<EcgRecord>> {
        val sorted = records.sortedWith(ORDER)
        if (sorted.size <= 1) return if (sorted.isEmpty()) emptyList() else listOf(sorted)
        val counts = HashMap<Long, Int>()
        for (i in 1 until sorted.size) {
            val step = (sorted[i].sequence - sorted[i - 1].sequence) and 0xFFFFFFFFL
            if (step > 0 && step < 1000) counts[step] = (counts[step] ?: 0) + 1
        }
        var usual = 1L
        var best = 0
        for ((step, count) in counts) {
            if (count > best || (count == best && step < usual)) {
                usual = step
                best = count
            }
        }
        val out = ArrayList<ArrayList<EcgRecord>>()
        out.add(arrayListOf(sorted[0]))
        for (i in 1 until sorted.size) {
            val dt = sorted[i].time - sorted[i - 1].time
            val step = (sorted[i].sequence - sorted[i - 1].sequence) and 0xFFFFFFFFL
            if (step == usual && dt >= 0 && dt <= MAX_RECORD_STEP_SECONDS) {
                out.last().add(sorted[i])
            } else {
                out.add(arrayListOf(sorted[i]))
            }
        }
        return out
    }

    /**
     * A run without the strap's start-up and stop records, which hold few or no samples for a whole second
     * of clock and would bias the rate. [typical] is the capture's median record length.
     * Swift twin: `EcgRateCalibrator.trimmedForTiming`.
     */
    fun trimmedForTiming(run: List<EcgRecord>, typical: Int): List<EcgRecord> {
        var from = 0
        var to = run.size
        while (from < to && run[from].samples.size * 10 < typical * 9) from += 1
        while (to > from && run[to - 1].samples.size * 10 < typical * 9) to -= 1
        return run.subList(from, to)
    }

    /**
     * The stretches of a run whose records are all usable. Beats are only looked for inside them: signal
     * without electrode contact swings between the converter's rails and would set the detector's scale.
     * Swift twin: `EcgRateCalibrator.usableSegments`.
     */
    fun usableSegments(run: List<EcgRecord>): List<IntRange> {
        val out = ArrayList<IntRange>()
        var start = -1
        for ((i, record) in run.withIndex()) {
            if (EcgQuality.score(record).isUsable) {
                if (start < 0) start = i
            } else if (start >= 0) {
                out.add(start until i)
                start = -1
            }
        }
        if (start >= 0) out.add(start until run.size)
        return out
    }

    /** Samples per second of the record clock, or null when no run is long enough or it is unsteady. */
    fun timing(records: List<EcgRecord>): Pair<EcgTimingEstimate?, EcgRateStatus> {
        var samples = 0.0
        var seconds = 0.0
        var intervals = 0
        val lengths = records.map { it.samples.size }.filter { it > 0 }.sorted()
        val typical = if (lengths.isEmpty()) 0 else lengths[lengths.size / 2]
        val usable = runs(records).map { trimmedForTiming(it, typical) }.filter { it.size >= 2 }
        for (run in usable) {
            for (i in 0 until run.size - 1) samples += run[i].samples.size.toDouble()
            seconds += run[run.size - 1].time - run[0].time
            intervals += run.size - 1
        }
        if (intervals < 3 || seconds < 2.0 || samples <= 0) return null to EcgRateStatus.TOO_FEW_RECORDS
        val rate = samples / seconds
        var residual = 0.0
        var points = 0
        for (run in usable) {
            var before = 0.0
            val offsets = ArrayList<Double>()
            for (record in run) {
                offsets.add(record.time - run[0].time - before / rate)
                before += record.samples.size.toDouble()
            }
            var sum = 0.0
            for (o in offsets) sum += o
            val mean = sum / offsets.size.toDouble()
            for (o in offsets) residual += if (o - mean < 0) mean - o else o - mean
            points += offsets.size
        }
        residual /= points.toDouble()
        if (residual > MAX_RESIDUAL_SECONDS) return null to EcgRateStatus.IRREGULAR_TIMING
        val confidence = minOf(1.0, intervals.toDouble() / 10.0) * (1.0 - residual)
        return EcgTimingEstimate(rate, confidence, residual) to EcgRateStatus.CALIBRATED
    }

    /** The strap's last non-zero averaged HR, when plausible. */
    fun strapHr(records: List<EcgRecord>): Double? =
        records.sortedWith(ORDER).lastOrNull { it.averageHR in 30..220 }?.averageHR?.toDouble()

    /** Heart rate of the median plausible interval, or null below [minimum] intervals. */
    fun medianHr(rrMs: List<Double>, minimum: Int): Double? {
        val kept = rrMs.filter { it >= 270 && it <= 2000 }.sorted()
        if (kept.size < minimum || kept.isEmpty()) return null
        val m = kept.size / 2
        val median = if (kept.size % 2 == 1) kept[m] else (kept[m - 1] + kept[m]) / 2.0
        return 60000.0 / median
    }

    /** Calibrate one capture against the R-R intervals the strap reported over the same window. */
    fun calibrate(records: List<EcgRecord>, referenceRrMs: List<Double>): EcgRateCalibration {
        val strap = strapHr(records)
        val rr = medianHr(referenceRrMs, MIN_RR_BEATS)
        val (estimate, timingStatus) = timing(records)

        fun refused(status: EcgRateStatus, waveform: Double? = null) =
            EcgRateCalibration(status, null, 0.0, estimate?.rateHz, waveform, strap, rr)

        val timing = estimate ?: return refused(timingStatus)
        val references = listOfNotNull(strap, rr)
        if (references.isEmpty()) return refused(EcgRateStatus.NO_REFERENCE)
        if (strap != null && rr != null && relativeError(strap, rr) > HR_TOLERANCE) {
            return refused(EcgRateStatus.REFERENCES_DISAGREE)
        }

        val intervals = ArrayList<Double>()
        for (run in runs(records)) {
            for (segment in usableSegments(run)) {
                intervals.addAll(EcgBeatDetector.detect(signal(run.slice(segment)), timing.rateHz).rrMs)
            }
        }
        val waveform = medianHr(intervals, MIN_WAVEFORM_INTERVALS) ?: return refused(EcgRateStatus.TOO_FEW_BEATS)
        var worst = 0.0
        for (reference in references) worst = maxOf(worst, relativeError(waveform, reference))
        if (worst > HR_TOLERANCE) return refused(EcgRateStatus.BEATS_DISAGREE, waveform)

        val agreement = 1.0 - 0.5 * worst / HR_TOLERANCE
        val corroboration = if (references.size == 2) 1.0 else 0.8
        return EcgRateCalibration(
            EcgRateStatus.CALIBRATED, timing.rateHz, timing.confidence * agreement * corroboration,
            timing.rateHz, waveform, strap, rr,
        )
    }

    /** The samples of one run, concatenated. */
    fun signal(run: List<EcgRecord>): DoubleArray {
        val out = DoubleArray(run.sumOf { it.samples.size })
        var at = 0
        for (record in run) for (s in record.samples) out[at++] = s.toDouble()
        return out
    }

    private fun relativeError(value: Double, reference: Double): Double {
        val d = value - reference
        return (if (d < 0) -d else d) / reference
    }
}
