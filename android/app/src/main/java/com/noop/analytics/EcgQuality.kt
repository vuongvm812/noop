package com.noop.analytics

import com.noop.protocol.EcgRecord
import com.noop.protocol.EcgRecordKind

/*
 * ECG signal quality. A score of the signal, not of the heart: nothing here is
 * clinical. The strap's quality code, unreadable mask and lead diagnostics have no established thresholds,
 * so they only ever lower a score. Swift twin: `EcgQuality.swift`.
 */

enum class EcgQualityIssue(val wire: String) {
    NO_SAMPLES("no_samples"),
    NO_CONTACT("no_contact"),
    STRAP_NO_SIGNAL("strap_no_signal"),
    LOW_AMPLITUDE("low_amplitude"),
    NOISE("noise"),
    UNSTABLE("unstable"),
    FLATLINE("flatline"),
    CLIPPING("clipping"),
    ARTEFACT("artefact"),
    LEAD_CHANGE("lead_change"),
    WEAK_BEATS("weak_beats"),
}

data class EcgRecordQuality(val score: Double, val issues: List<EcgQualityIssue>) {
    val isUsable: Boolean get() = score >= EcgQuality.USABLE_SCORE
}

object EcgQuality {
    const val USABLE_SCORE = 0.5

    /** [beatConfidence] is the mean confidence of the beats inside the record, when a detector ran. */
    fun score(record: EcgRecord, beatConfidence: Double? = null): EcgRecordQuality {
        val n = record.samples.size
        if (n == 0) return EcgRecordQuality(0.0, listOf(EcgQualityIssue.NO_SAMPLES))
        val issues = ArrayList<EcgQualityIssue>()
        var score = 1.0
        if (!record.contact) {
            score = 0.0
            issues.add(EcgQualityIssue.NO_CONTACT)
        }
        if (record.qualityRaw == 0) {
            score *= 0.5
            issues.add(EcgQualityIssue.STRAP_NO_SIGNAL)
        }
        if (record.unreadableRaw and 0x01 != 0) {
            score *= 0.6
            issues.add(EcgQualityIssue.LOW_AMPLITUDE)
        }
        if (record.unreadableRaw and 0x02 != 0) {
            score *= 0.5
            issues.add(EcgQualityIssue.NOISE)
        }
        if (record.unreadableRaw and 0x04 != 0) {
            score *= 0.5
            issues.add(EcgQualityIssue.UNSTABLE)
        }

        // Runs of one repeated value: no signal is reaching the converter.
        val flatRun = maxOf(8, n / 20)
        var flat = 0
        var run = 1
        for (i in 1..n) {
            if (i < n && record.samples[i] == record.samples[i - 1]) {
                run += 1
            } else {
                if (run >= flatRun) flat += run
                run = 1
            }
        }
        if (flat > 0) {
            score *= 1.0 - flat.toDouble() / n.toDouble()
            issues.add(EcgQualityIssue.FLATLINE)
        }

        // Samples pinned at the converter's limit, or piling up on the record's own extremes.
        val limit = if (record.kind == EcgRecordKind.R16) 131_071 else 32_767
        var low = record.samples[0]
        var high = record.samples[0]
        for (s in record.samples) {
            low = minOf(low, s)
            high = maxOf(high, s)
        }
        var pinned = 0
        var extreme = 0
        for (s in record.samples) {
            if (s >= limit || s <= -limit) pinned += 1
            if (s == low || s == high) extreme += 1
        }
        var clipped = pinned.toDouble() / n.toDouble()
        if (low != high && extreme > maxOf(4, n / 25)) clipped = maxOf(clipped, extreme.toDouble() / n.toDouble())
        if (clipped > 0) {
            score *= 1.0 - minOf(1.0, clipped * 5.0)
            issues.add(EcgQualityIssue.CLIPPING)
        }

        // A record swinging across more than half of the 18-bit span is electrode or motion artefact, not a
        // heartbeat. R16 only: R17 is filtered on another scale and has not been measured.
        if (record.kind == EcgRecordKind.R16 && high - low > limit) {
            score *= 0.2
            issues.add(EcgQualityIssue.ARTEFACT)
        }

        // Which flag-7 value means contact is not established, so only a CHANGE inside one record counts.
        val first = record.sampleFlags.firstOrNull()
        if (first != null && record.sampleFlags.any { (it xor first) and EcgRecord.SAMPLE_FLAG7 != 0 }) {
            score *= 0.7
            issues.add(EcgQualityIssue.LEAD_CHANGE)
        }

        if (beatConfidence != null) {
            score *= 0.5 + 0.5 * beatConfidence
            if (beatConfidence < 0.5) issues.add(EcgQualityIssue.WEAK_BEATS)
        }
        return EcgRecordQuality(score, issues)
    }

    /** Seconds a record covers, from the measured record-clock rate; zero when there is none. */
    fun seconds(record: EcgRecord, timingRateHz: Double?): Double =
        if (timingRateHz == null || timingRateHz <= 0) 0.0 else record.samples.size.toDouble() / timingRateHz
}
