package com.noop.data

import androidx.room.Entity

/**
 * One `ecgCapture` row (v46 / MIGRATION_45_46): what NOOP derived from one banked ECG reading. The columns
 * from [hrvRmssd] to [rhythmModelVersion] come from analyses layered on top of this table; building the row
 * leaves them null. Swift twin: `EcgCaptureRow` (GRDB `v52-ecg-capture`). See docs/ECG_CAPTURES.md.
 */
@Entity(tableName = "ecgCapture", primaryKeys = ["deviceId", "startTs"])
data class EcgCaptureEntity(
    val deviceId: String,
    val startTs: Long,
    val endTs: Long,
    val recordCount: Int,
    val sampleCount: Int,
    /** Null when the rate could not be calibrated. */
    val sampleRateHz: Double?,
    val rateConfidence: Double,
    val rateStatus: String,
    val quality: Double,
    val usableSeconds: Double,
    val beatCount: Int?,
    val meanHr: Double?,
    val hrvRmssd: Double? = null,
    val hrvSdnn: Double? = null,
    val hrvBeats: Int? = null,
    val pttMeanMs: Double? = null,
    val pttSdMs: Double? = null,
    val prMs: Double? = null,
    val qrsMs: Double? = null,
    val qtMs: Double? = null,
    val qtcMs: Double? = null,
    val pWaveScore: Double? = null,
    val rhythmClass: String? = null,
    val rhythmConfidence: Double? = null,
    val rhythmAlertedAt: Long? = null,
    val rhythmModelVersion: String? = null,
    val analysisVersion: Int,
) {
    /** True when both rows describe the same samples read the same way. */
    fun sameBasis(other: EcgCaptureEntity): Boolean =
        startTs == other.startTs && endTs == other.endTs && recordCount == other.recordCount &&
            sampleCount == other.sampleCount && sampleRateHz == other.sampleRateHz &&
            analysisVersion == other.analysisVersion

    companion object {
        /**
         * [fresh] carrying over what later analyses wrote on [old]. Results are dropped when the basis
         * changed, except `rhythmAlertedAt`: an alert already shown must not be shown again. A pulse or
         * morphology value [fresh] already holds wins over the old one.
         */
        fun merged(fresh: EcgCaptureEntity, old: EcgCaptureEntity): EcgCaptureEntity {
            val row = fresh.copy(rhythmAlertedAt = old.rhythmAlertedAt)
            if (!fresh.sameBasis(old)) return row
            return row.copy(
                hrvRmssd = old.hrvRmssd, hrvSdnn = old.hrvSdnn, hrvBeats = old.hrvBeats,
                pttMeanMs = fresh.pttMeanMs ?: old.pttMeanMs, pttSdMs = fresh.pttSdMs ?: old.pttSdMs,
                prMs = fresh.prMs ?: old.prMs, qrsMs = fresh.qrsMs ?: old.qrsMs,
                qtMs = fresh.qtMs ?: old.qtMs, qtcMs = fresh.qtcMs ?: old.qtcMs,
                pWaveScore = fresh.pWaveScore ?: old.pWaveScore,
                rhythmClass = old.rhythmClass, rhythmConfidence = old.rhythmConfidence,
                rhythmModelVersion = old.rhythmModelVersion,
            )
        }

        /**
         * The row to write for [fresh] over the stored rows it replaces (newest first), or null when that
         * would change nothing. The row with the same start wins, else the one with most records.
         */
        fun derived(fresh: EcgCaptureEntity, replaced: List<EcgCaptureEntity>): EcgCaptureEntity? {
            val old = replaced.firstOrNull { it.startTs == fresh.startTs }
                ?: replaced.maxByOrNull { it.recordCount }
                ?: return fresh
            val row = merged(fresh, old)
                .copy(rhythmAlertedAt = replaced.mapNotNull { it.rhythmAlertedAt }.maxOrNull())
            return if (row == old && replaced.size == 1) null else row
        }
    }
}

/** The reads and writes the capture pass needs; [WhoopRepository] provides them. */
interface EcgCaptureStore {
    /** The record second of every banked ECG record, ascending. */
    suspend fun ecgRecordTimestamps(deviceId: String): List<Long>

    /** Captures of one device, newest first. */
    suspend fun ecgCaptures(deviceId: String, limit: Int = 500): List<EcgCaptureEntity>

    /** The stored records of one capture, in order. */
    suspend fun ecgWaveformRecords(deviceId: String, from: Long, to: Long): List<EcgWaveformSampleEntity>

    /**
     * R-R intervals beside a capture, from one channel: the standard 0x2A37 profile, else WHOOP 5 history,
     * whichever first has enough plausible intervals, else whichever has more.
     */
    suspend fun ecgReferenceRr(deviceId: String, from: Long, to: Long): List<Double>

    /**
     * Merge a freshly derived row with the stored ones and write it, reading and writing in one
     * transaction. Returns false when nothing changed.
     */
    suspend fun saveDerivedEcgCapture(fresh: EcgCaptureEntity, replacingStartTs: List<Long>): Boolean

    /** Store the ECG HRV result; false when the row is gone or no longer holds [recordCount] records. */
    suspend fun saveEcgHrv(
        deviceId: String,
        startTs: Long,
        recordCount: Int,
        rmssd: Double,
        sdnn: Double,
        beats: Int,
    ): Boolean

    /** The stored optical (v26) windows in a span, ascending. */
    suspend fun ecgOpticalSamples(deviceId: String, from: Long, to: Long, limit: Int): List<PpgWaveformSampleEntity>

    /** Sub-second words of the optical windows in a span, by window second. */
    suspend fun ecgOpticalSubseconds(deviceId: String, from: Long, to: Long): Map<Long, Int>

    /**
     * Store the pulse-arrival and morphology columns of [row], only while the stored capture still has the
     * same basis. False when it changed, is gone, or already holds these values.
     */
    suspend fun saveEcgBeatMetrics(row: EcgCaptureEntity): Boolean
}

/** The writer of the rhythm columns, beside the reads the rhythm pass needs. Swift twin: `EcgRhythmStore`. */
interface EcgRhythmStore : EcgCaptureStore {
    /**
     * Store the rhythm result computed from [basis]. Nothing is written when the stored row has since changed
     * basis, or already carries this result. True when the row changed.
     */
    suspend fun saveEcgRhythm(
        basis: EcgCaptureEntity,
        rhythmClass: String,
        confidence: Double,
        modelVersion: String,
    ): Boolean
}
