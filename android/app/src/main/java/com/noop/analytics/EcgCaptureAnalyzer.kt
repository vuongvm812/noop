package com.noop.analytics

import com.noop.data.EcgCaptureEntity
import com.noop.data.EcgCaptureStore
import com.noop.data.EcgRhythmStore
import com.noop.protocol.EcgCaptureAssembler
import com.noop.protocol.EcgRecord
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock

/**
 * Keeps `ecgCapture` in step with the banked records. Idempotent: an unchanged, settled capture is not read
 * again, and an unchanged result is not rewritten. Swift twin: `EcgCaptureAnalyzer`.
 */
object EcgCaptureAnalyzer {
    /** An uncalibrated capture is retried this long, while its reference R-R may still be arriving. */
    const val RETRY_SECONDS = 7L * 86_400L
    /** Only this many stored records of one capture are decoded and analysed. */
    const val MAX_RECORDS = 600
    /** Statuses that later reference data can change. */
    private val RETRYABLE = setOf(
        EcgRateStatus.NO_REFERENCE.wire,
        EcgRateStatus.REFERENCES_DISAGREE.wire,
        EcgRateStatus.BEATS_DISAGREE.wire,
    )
    private val refreshLock = Mutex()
    private const val RR_LEAD_SECONDS = 2L
    private const val RR_TAIL_SECONDS = 3L

    /** Returns how many capture rows were written. One pass runs at a time. */
    suspend fun refresh(
        store: EcgCaptureStore,
        deviceId: String,
        now: Long = System.currentTimeMillis() / 1000L,
    ): Int = refreshLock.withLock { refreshNow(store, deviceId, now) }

    /**
     * [refresh], then the rhythm pass. Only for a wearer who has accepted the rhythm consent.
     * Swift twin: `EcgCaptureAnalyzer.refreshWithRhythm`.
     */
    suspend fun refreshWithRhythm(
        store: EcgRhythmStore,
        deviceId: String,
        now: Long = System.currentTimeMillis() / 1000L,
    ): Int = refreshLock.withLock {
        val written = refreshNow(store, deviceId, now)
        EcgRhythmPass.run(store, deviceId)
        written
    }

    private suspend fun refreshNow(store: EcgCaptureStore, deviceId: String, now: Long): Int {
        val timestamps = store.ecgRecordTimestamps(deviceId)
        if (timestamps.isEmpty()) return 0
        val existing = store.ecgCaptures(deviceId, timestamps.size + 1_000)
        var written = 0
        for (group in EcgCaptureAssembler.groups(timestamps)) {
            val start = timestamps[group.first]
            val end = timestamps[group.last]
            val count = group.last - group.first + 1
            val overlapping = existing.filter { it.startTs <= end && it.endTs >= start }
            val same = overlapping.firstOrNull { it.startTs == start }
            if (same != null && overlapping.size == 1 && same.endTs == end && same.recordCount == count &&
                same.analysisVersion == EcgCaptureAnalysis.ANALYSIS_VERSION &&
                (same.sampleRateHz != null || same.rateStatus !in RETRYABLE || now - end > RETRY_SECONDS)
            ) {
                EcgBeatMetrics.update(store, same, now = now)
                continue
            }
            // Retention has eaten the front of this reading: the stored row describes more than is left.
            if (overlapping.any { it.startTs < start && it.recordCount > count }) continue

            val records = records(store, deviceId, start, end)
            if (records.isEmpty()) continue
            val rr = store.ecgReferenceRr(deviceId, start - RR_LEAD_SECONDS, end + RR_TAIL_SECONDS)
            val analysis = EcgCaptureAnalysis.analyze(records, rr)
            // One write carries the row with its pulse and morphology columns, so none can be left behind.
            val row = EcgBeatMetrics.filled(store, row(deviceId, start, end, count, analysis), analysis)
            if (store.saveDerivedEcgCapture(row, overlapping.map { it.startTs })) {
                written += 1
                // The HRV columns describe the row just written, from the same analysis.
                val hrv = EcgHrv.compute(analysis)
                if (hrv is EcgHrv.Outcome.Value) {
                    val r = hrv.reading
                    store.saveEcgHrv(deviceId, start, count, r.rmssd, r.sdnn, r.beats)
                }
            }
        }
        return written
    }

    /**
     * The analysis of one stored capture with the row's calibration, or null once retention has dropped its
     * records. Swift twin: `EcgCaptureAnalyzer.load`.
     */
    suspend fun load(store: EcgCaptureStore, capture: EcgCaptureEntity): EcgCaptureAnalysis? {
        val records = records(store, capture.deviceId, capture.startTs, capture.endTs)
        if (records.isEmpty()) return null
        val calibration = EcgRateCalibration(
            status = EcgRateStatus.entries.firstOrNull { it.wire == capture.rateStatus } ?: EcgRateStatus.NO_REFERENCE,
            rateHz = capture.sampleRateHz, confidence = capture.rateConfidence,
            timingRateHz = EcgRateCalibrator.timing(records).first?.rateHz,
            waveformHr = null, strapHr = null, rrHr = null,
        )
        return EcgCaptureAnalysis.analyze(records, calibration)
    }

    /** Swift twin: `EcgCaptureAnalyzer.records`. */
    private suspend fun records(store: EcgCaptureStore, deviceId: String, from: Long, to: Long): List<EcgRecord> =
        store.ecgWaveformRecords(deviceId, from, to)
            .take(MAX_RECORDS)
            .mapNotNull { EcgRecord.fromStoredR16(it.record) }

    fun row(
        deviceId: String,
        startTs: Long,
        endTs: Long,
        recordCount: Int,
        analysis: EcgCaptureAnalysis,
    ) = EcgCaptureEntity(
        deviceId = deviceId, startTs = startTs, endTs = endTs, recordCount = recordCount,
        sampleCount = analysis.samples.size, sampleRateHz = analysis.calibration.rateHz,
        rateConfidence = analysis.calibration.confidence, rateStatus = analysis.calibration.status.wire,
        quality = analysis.quality, usableSeconds = analysis.usableSeconds, beatCount = analysis.beatCount,
        meanHr = analysis.meanHr, analysisVersion = EcgCaptureAnalysis.ANALYSIS_VERSION,
    )
}
