package com.noop.protocol

/*
 * ECG records as samples + timing, and the grouping of records into captures.
 *
 * One shape for the two ECG record layouts, so analysis does not care whether a record came off the live
 * channel (R17) or the history offload (R16). Wire structure only: no sample rate, no volts per count and
 * nothing clinical (docs/PROTOCOL_ECG.md). Swift twin: `Whoop5EcgCapture.swift`.
 */

enum class EcgRecordKind { R16, R17 }

/** One ECG record reduced to what analysis reads. Swift twin: `EcgRecord`. */
data class EcgRecord(
    val kind: EcgRecordKind,
    val sequence: Long,
    val strapSeconds: Long,
    /** 1/32768 s. */
    val subseconds: Int,
    val samples: IntArray,
    /** One entry per sample, bits [SAMPLE_FLAG6] / [SAMPLE_FLAG7]. */
    val sampleFlags: IntArray,
    val qualityRaw: Int,
    /** Electrode presence, flags bit 3. */
    val contact: Boolean,
    val unreadableRaw: Int,
    /** The strap's averaged HR byte; 0 when it has none. */
    val averageHR: Int,
    val liveHR: Int,
    /** R16 lead-off diagnostics, verbatim; null / empty on R17. */
    val leadsOffCount: Int? = null,
    val leadsOffI: List<Int> = emptyList(),
    val leadsOffQ: List<Int> = emptyList(),
) {
    /** The record's own clock in seconds. */
    val time: Double get() = strapSeconds.toDouble() + subseconds.toDouble() / 32768.0

    companion object {
        /** The R16 slot's flag 6. Always clear on R17. */
        const val SAMPLE_FLAG6 = 0x01

        /** The R16 slot's flag 7 (slow lead-state stream). Always clear on R17. */
        const val SAMPLE_FLAG7 = 0x02

        fun of(r: LabradorR16): EcgRecord = EcgRecord(
            kind = EcgRecordKind.R16, sequence = r.sequence, strapSeconds = r.strapSeconds,
            subseconds = r.subseconds, samples = r.samples.toIntArray(),
            sampleFlags = IntArray(r.sampleTags.size) { (r.sampleTags[it] shr 6) and 0x03 },
            qualityRaw = r.signalQualityRaw, contact = r.presence, unreadableRaw = r.unreadable.raw,
            averageHR = r.averageHR, liveHR = r.liveHR, leadsOffCount = r.leadsOffCountRaw,
            leadsOffI = r.leadsOffIRaw, leadsOffQ = r.leadsOffQRaw,
        )

        fun of(r: LabradorR17): EcgRecord = EcgRecord(
            kind = EcgRecordKind.R17, sequence = r.sequence, strapSeconds = r.strapSeconds,
            subseconds = r.subseconds, samples = r.samples.toIntArray(),
            sampleFlags = IntArray(r.samples.size),
            qualityRaw = r.signalQualityRaw, contact = r.presence, unreadableRaw = r.unreadable.raw,
            averageHR = r.averageHR, liveHR = r.liveHR,
        )

        /** Decode one stored `ecgWaveformSample.record` (the R16 inner bytes). */
        fun fromStoredR16(inner: ByteArray): EcgRecord? =
            Whoop5Ecg.parseR16(inner.map { it.toInt() and 0xFF })?.let { of(it) }
    }
}

/**
 * The one rule that says which stored records belong to the same reading: neighbouring record seconds no
 * more than [MAX_GAP_SECONDS] apart. Swift twin: `EcgCaptureAssembler`.
 */
object EcgCaptureAssembler {
    const val MAX_GAP_SECONDS = 10L

    fun sameCapture(earlierTs: Long, laterTs: Long, maxGapSeconds: Long = MAX_GAP_SECONDS): Boolean =
        laterTs - earlierTs <= maxGapSeconds

    /** Index ranges of each capture in [timestamps], which must be in ascending order. */
    fun groups(timestamps: List<Long>, maxGapSeconds: Long = MAX_GAP_SECONDS): List<IntRange> {
        if (timestamps.isEmpty()) return emptyList()
        val out = ArrayList<IntRange>()
        var start = 0
        for (i in 1 until timestamps.size) {
            if (!sameCapture(timestamps[i - 1], timestamps[i], maxGapSeconds)) {
                out.add(start until i)
                start = i
            }
        }
        out.add(start until timestamps.size)
        return out
    }
}
