package com.noop.analytics

import com.noop.data.EcgCaptureEntity
import com.noop.data.EcgRhythmStore

/** The versioned opt-in the rhythm pass waits for. Swift twin: `EcgRhythmConsent`. */
object EcgRhythmConsent {
    const val CURRENT_VERSION = "1"
    const val ACCEPTED_VERSION_KEY = "noopEcgRhythmConsentVersion"

    fun isAccepted(prefs: android.content.SharedPreferences): Boolean =
        prefs.getString(ACCEPTED_VERSION_KEY, null) == CURRENT_VERSION
}

/**
 * Keeps the rhythm columns in step with the captures: the last step of [EcgCaptureAnalyzer.refreshWithRhythm], run only
 * with the wearer's rhythm consent. Android has no consent screen, notification or capture viewer yet, so
 * nothing records that consent today. Swift twin: `EcgRhythmPass`.
 */
object EcgRhythmPass {
    /** Returns how many rows were written. */
    suspend fun run(store: EcgRhythmStore, deviceId: String): Int {
        var written = 0
        for (capture in store.ecgCaptures(deviceId)) {
            if (capture.rhythmModelVersion == EcgRhythmClassifier.modelVersion(capture.pWaveScore)) continue
            val result = classify(store, capture) ?: continue
            if (store.saveEcgRhythm(capture, result.rhythm.wire, result.confidence, result.modelVersion)) written += 1
        }
        return written
    }

    /** The result for one stored capture, or null when its waveform is no longer all there. */
    suspend fun classify(store: EcgRhythmStore, capture: EcgCaptureEntity): EcgRhythmResult? {
        // The row alone settles these, without reading the waveform.
        if (capture.sampleRateHz == null || capture.usableSeconds < EcgRhythmClassifier.MIN_USABLE_SECONDS) {
            return EcgRhythmClassifier.classify(
                emptyList(), capture.usableSeconds, capture.sampleRateHz != null, capture.pWaveScore,
            )
        }
        val analysis = EcgCaptureAnalyzer.load(store, capture) ?: return null
        if (analysis.samples.size != capture.sampleCount) return null
        return EcgRhythmClassifier.classify(analysis.rrStretches, capture.usableSeconds, true, capture.pWaveScore)
    }
}
