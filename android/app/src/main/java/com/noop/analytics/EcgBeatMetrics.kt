package com.noop.analytics

import com.noop.data.EcgCaptureEntity
import com.noop.data.EcgCaptureStore
import com.noop.data.PpgWaveformSampleEntity
import com.noop.data.StreamPersistence
import com.noop.protocol.EcgRecord
import com.noop.protocol.isSaturatedPpgDelta
import com.noop.protocol.ppgWaveformAbsolute
import kotlin.math.abs

/**
 * Joins the capture pass to the pulse-arrival and morphology analyses and writes `ecgCapture`'s columns for
 * them. Swift twin: `EcgBeatMetrics`.
 */
object EcgBeatMetrics {
    /** A v26 window holds one base code and this many deltas. */
    private const val DELTAS_PER_WINDOW = 24
    private const val TICKS_PER_SECOND = 32_768.0
    private const val LEAD_SECONDS = 2L
    private const val TAIL_SECONDS = 3L
    private const val WINDOW_LIMIT = 200_000
    /** Largest distance of one ECG record's clock from its run's fitted clock. Real captures reach 0.016 s. */
    private const val MAX_CLOCK_DEVIATION_SECONDS = 0.050

    /** The usable, contiguous stretches of a capture with the beats inside each. */
    fun stretches(analysis: EcgCaptureAnalysis): List<EcgStretch> {
        val out = ArrayList<EcgStretch>()
        var from: Int? = null
        var to = 0
        var next = 0
        fun flush() {
            val start = from ?: return
            val peaks = ArrayList<Int>()
            while (next < analysis.peaks.size && analysis.peaks[next] < to) {
                if (analysis.peaks[next] >= start) peaks.add(analysis.peaks[next] - start)
                next += 1
            }
            out.add(EcgStretch(DoubleArray(to - start) { analysis.samples[start + it].toDouble() }, peaks))
            from = null
        }
        for (span in analysis.spans) {
            if (span.startsRun || !span.quality.isUsable) flush()
            if (!span.quality.isUsable) continue
            if (from == null) from = span.start
            to = span.start + span.count
        }
        flush()
        return out
    }

    /** Null when the capture is uncalibrated or holds too few alike beats. */
    fun morphology(analysis: EcgCaptureAnalysis): EcgMorphology? {
        val rate = analysis.calibration.rateHz ?: return null
        return EcgMorphologyAnalyzer.analyze(stretches(analysis), rate)
    }

    /**
     * Wall-clock seconds of the R peaks in usable records. [wallTimes] are those of the runs' records,
     * flattened, one per span; part-filled start and stop records are left out of the clock fit. Null when a
     * record used in a fit is too far from it to trust the beat times.
     */
    fun rTimes(analysis: EcgCaptureAnalysis, wallTimes: List<Double>): List<Double>? {
        val rate = analysis.calibration.rateHz
        if (rate == null || wallTimes.size != analysis.spans.size) return emptyList()
        val lengths = analysis.spans.map { it.count }.filter { it > 0 }.sorted()
        val typical = if (lengths.isEmpty()) 0 else lengths[lengths.size / 2]
        val out = ArrayList<Double>()
        var first = 0
        var next = 0
        while (first < analysis.spans.size) {
            var last = first + 1
            while (last < analysis.spans.size && !analysis.spans[last].startsRun) last += 1
            val base = analysis.spans[first].start
            val offsets = ArrayList<Double>()
            var sum = 0.0
            for (i in first until last) {
                if (analysis.spans[i].count * 10 >= typical * 9) {
                    val offset = wallTimes[i] - (analysis.spans[i].start - base).toDouble() / rate
                    offsets.add(offset)
                    sum += offset
                }
            }
            val count = offsets.size
            for (offset in offsets) {
                if (abs(offset - sum / count.toDouble()) > MAX_CLOCK_DEVIATION_SECONDS) return null
            }
            for (i in first until last) {
                val span = analysis.spans[i]
                while (next < analysis.peaks.size && analysis.peaks[next] < span.start + span.count) {
                    if (count > 0 && span.quality.isUsable && analysis.peaks[next] >= span.start) {
                        out.add(sum / count.toDouble() + (analysis.peaks[next] - base).toDouble() / rate)
                    }
                    next += 1
                }
            }
            first = last
        }
        return out
    }

    /** Windows that can be placed in time, and whether none can only for want of a sub-second. */
    fun opticalWindows(
        stored: List<PpgWaveformSampleEntity>,
        subseconds: Map<Long, Int>,
    ): Pair<List<EcgOpticalWindow>, Boolean> {
        val out = ArrayList<EcgOpticalWindow>()
        var untimed = false
        for (sample in stored) {
            // A clamped delta loses level for the rest of the window, so such a window is dropped.
            val deltas = StreamPersistence.unpackPpgSamples(sample.samples)
            if (deltas.size != DELTAS_PER_WINDOW || deltas.any { isSaturatedPpgDelta(it) }) continue
            val values = ppgWaveformAbsolute(sample.baseCode, deltas) ?: continue
            val word = subseconds[sample.ts]
            if (word == null || word < 0 || word.toDouble() >= TICKS_PER_SECOND) {
                untimed = true
                continue
            }
            out.add(
                EcgOpticalWindow(
                    sample.ts.toDouble() + word.toDouble() / TICKS_PER_SECOND,
                    DoubleArray(values.size) { values[it].toDouble() },
                    sample.burstIndex,
                ),
            )
        }
        return out to (untimed && out.isEmpty())
    }

    /** Pulse arrival time of one analysed capture, from whatever optical windows are still stored. */
    suspend fun pulseArrival(
        store: EcgCaptureStore,
        capture: EcgCaptureEntity,
        analysis: EcgCaptureAnalysis,
    ): EcgPulseArrivalResult {
        val from = capture.startTs - LEAD_SECONDS
        val to = capture.endTs + TAIL_SECONDS
        val stored = store.ecgOpticalSamples(capture.deviceId, from, to, WINDOW_LIMIT)
        if (stored.isEmpty()) return refusal(EcgPulseArrivalStatus.NO_OPTICAL)
        val (windows, untimed) = opticalWindows(stored, store.ecgOpticalSubseconds(capture.deviceId, from, to))
        if (windows.isEmpty()) {
            return refusal(
                if (untimed) EcgPulseArrivalStatus.NO_SUBSECOND else EcgPulseArrivalStatus.TOO_FEW_WINDOWS,
            )
        }
        val records = ArrayList<EcgRecord>()
        // The ECG record times, in the corrected wall clock the rows are keyed by.
        val wall = HashMap<EcgRecord, Double>()
        for (row in store.ecgWaveformRecords(capture.deviceId, capture.startTs, capture.endTs)
            .take(EcgCaptureAnalyzer.MAX_RECORDS)) {
            val record = EcgRecord.fromStoredR16(row.record) ?: continue
            records.add(record)
            wall[record] = row.ts.toDouble() + record.subseconds.toDouble() / TICKS_PER_SECOND
        }
        val times = EcgRateCalibrator.runs(records).flatten().mapNotNull { wall[it] }
        val beats = rTimes(analysis, times) ?: return refusal(EcgPulseArrivalStatus.IRREGULAR_TIMING)
        return EcgPulseArrival.analyze(beats, analysis.rrMs, windows)
    }

    /** Swift twin: `EcgBeatMetrics.refusal`. */
    private fun refusal(status: EcgPulseArrivalStatus) = EcgPulseArrivalResult(status, null, null, null, 0, 0)

    /** [capture] with its pulse and morphology columns computed from [analysis]; unchanged when uncalibrated. */
    suspend fun filled(
        store: EcgCaptureStore,
        capture: EcgCaptureEntity,
        analysis: EcgCaptureAnalysis,
    ): EcgCaptureEntity {
        if (capture.sampleRateHz == null) return capture
        val pulse = pulseArrival(store, capture, analysis)
        val beat = morphology(analysis)
        return capture.copy(
            pttMeanMs = pulse.meanMs, pttSdMs = pulse.sdMs, prMs = beat?.prMs, qrsMs = beat?.qrsMs,
            qtMs = beat?.qtMs, qtcMs = beat?.qtcFridericiaMs, pWaveScore = beat?.pWaveScore,
        )
    }

    /** Retry the pulse arrival of a recent, settled capture whose optical windows may have arrived since. */
    suspend fun update(store: EcgCaptureStore, capture: EcgCaptureEntity, now: Long) {
        if (capture.sampleRateHz == null) return
        if (capture.pttMeanMs != null || now - capture.endTs > EcgCaptureAnalyzer.RETRY_SECONDS) return
        if (store.ecgOpticalSamples(capture.deviceId, capture.startTs, capture.endTs, 1).isEmpty()) return
        val records = store.ecgWaveformRecords(capture.deviceId, capture.startTs, capture.endTs)
            .take(EcgCaptureAnalyzer.MAX_RECORDS)
            .mapNotNull { EcgRecord.fromStoredR16(it.record) }
        if (records.isEmpty()) return
        val calibration = EcgRateCalibration(
            status = EcgRateStatus.entries.firstOrNull { it.wire == capture.rateStatus }
                ?: EcgRateStatus.NO_REFERENCE,
            rateHz = capture.sampleRateHz, confidence = capture.rateConfidence,
            timingRateHz = EcgRateCalibrator.timing(records).first?.rateHz,
            waveformHr = null, strapHr = null, rrHr = null,
        )
        val analysis = EcgCaptureAnalysis.analyze(records, calibration)
        store.saveEcgBeatMetrics(filled(store, capture, analysis))
    }
}
