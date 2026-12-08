package com.noop.analytics

import com.noop.protocol.EcgRecord

/*
 * The pure whole-capture pass: calibration, beats, per-record quality and the summary the `ecgCapture`
 * table stores. Swift twin: `EcgCaptureAnalysis.swift`.
 */

data class EcgCaptureAnalysis(
    val calibration: EcgRateCalibration,
    /** Every sample of the capture in order, uncalibrated amplitude. */
    val samples: IntArray,
    val spans: List<Span>,
    /** Beat positions in [samples]; empty when uncalibrated. */
    val peaks: List<Int>,
    /** Intervals between neighbouring beats of the same usable stretch; empty when uncalibrated. */
    val rrMs: List<Double>,
    /** Mean record score, 0..1. */
    val quality: Double,
    val usableSeconds: Double,
    val beatCount: Int?,
    val meanHr: Double?,
    /** Per entry of [rrMs]: true when it starts on the beat the entry before it ended on. */
    val rrFollows: List<Boolean> = emptyList(),
) {
    /** [rrMs] split by usable stretch, so no successive difference is taken across a gap. */
    val rrStretches: List<List<Double>>
        get() {
            val out = ArrayList<MutableList<Double>>()
            for ((i, rr) in rrMs.withIndex()) {
                if (i > 0 && rrFollows.getOrElse(i) { false }) out.last().add(rr) else out.add(mutableListOf(rr))
            }
            return out
        }

    companion object {
        /** Bumped whenever the numbers this produces change, so stored captures are recomputed. */
        const val ANALYSIS_VERSION = 3

        /** Swift twin: `EcgCaptureAnalysis.analyze(records:referenceRrMs:)`. */
        fun analyze(records: List<EcgRecord>, referenceRrMs: List<Double>): EcgCaptureAnalysis =
            analyze(records, EcgRateCalibrator.calibrate(records, referenceRrMs))

        /**
         * Everything after calibration, for a caller that already holds one.
         * Swift twin: `EcgCaptureAnalysis.analyze(records:calibration:)`.
         */
        fun analyze(records: List<EcgRecord>, calibration: EcgRateCalibration): EcgCaptureAnalysis {
            val samples = IntArray(records.sumOf { it.samples.size })
            val spans = ArrayList<Span>()
            val peaks = ArrayList<Int>()
            val rr = ArrayList<Double>()
            val follows = ArrayList<Boolean>()
            var scoreSum = 0.0
            var usable = 0.0
            var scored = 0
            var runStart = 0
            for (run in EcgRateCalibrator.runs(records)) {
                var at = runStart
                for (record in run) {
                    record.samples.copyInto(samples, at)
                    at += record.samples.size
                }
                // Beat positions and confidences relative to the run.
                val found = ArrayList<Int>()
                val confidences = ArrayList<Double>()
                val rate = calibration.rateHz
                if (rate != null) {
                    var segmentStart = 0
                    var record = 0
                    for (segment in EcgRateCalibrator.usableSegments(run)) {
                        while (record < segment.first) {
                            segmentStart += run[record].samples.size
                            record += 1
                        }
                        val beats = EcgBeatDetector.detect(EcgRateCalibrator.signal(run.slice(segment)), rate)
                        for (p in beats.peaks) found.add(segmentStart + p)
                        for (c in beats.confidences) confidences.add(c)
                        for (interval in beats.rrMs) rr.add(interval)
                        for (i in beats.rrMs.indices) follows.add(i > 0)
                    }
                    for (p in found) peaks.add(runStart + p)
                }
                var offset = 0
                var next = 0 // first beat at or after the current record; beats are in sample order
                for ((i, record) in run.withIndex()) {
                    val end = offset + record.samples.size
                    var sum = 0.0
                    var count = 0
                    while (next < found.size && found[next] < end) {
                        sum += confidences[next]
                        count += 1
                        next += 1
                    }
                    val quality = EcgQuality.score(record, if (count > 0) sum / count.toDouble() else null)
                    spans.add(Span(runStart + offset, record.samples.size, quality, i == 0))
                    scoreSum += quality.score
                    scored += 1
                    if (quality.isUsable) usable += EcgQuality.seconds(record, calibration.timingRateHz)
                    offset = end
                }
                runStart = at
            }
            var kept = 0.0
            var keptCount = 0
            for (interval in rr) {
                if (interval >= 270 && interval <= 2000) {
                    kept += interval
                    keptCount += 1
                }
            }
            return EcgCaptureAnalysis(
                calibration = calibration, samples = samples, spans = spans, peaks = peaks, rrMs = rr,
                quality = if (scored > 0) scoreSum / scored.toDouble() else 0.0,
                usableSeconds = usable,
                beatCount = if (calibration.isCalibrated) peaks.size else null,
                meanHr = if (keptCount > 0) 60000.0 / (kept / keptCount.toDouble()) else null,
                rrFollows = follows,
            )
        }
    }

    /** One record's place in [samples]; [startsRun] when it does not follow on from the one before. */
    data class Span(val start: Int, val count: Int, val quality: EcgRecordQuality, val startsRun: Boolean)
}
