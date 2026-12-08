import Foundation
import WhoopStore

// MARK: - Keeping the rhythm columns in step with the captures
//
// Runs as the last step of `EcgCaptureAnalyzer.refreshWithRhythm`, and only when the wearer has accepted the rhythm
// consent. Idempotent: a capture already scored by the current model is not read again. A basis change
// clears the stored result (`EcgCaptureRow.merged`), which brings the capture back here.
// Kotlin twin: `com.noop.analytics.EcgRhythmPass`.

public enum EcgRhythmPass {
    /// A reading older than this raises no notification: it would arrive as news about a long-gone moment.
    public static let alertMaxAgeSeconds = 7 * 86_400

    /// Returns how many rows were written.
    /// Kotlin twin: `EcgRhythmPass.run`.
    @discardableResult
    public static func run(store: WhoopStore, deviceId: String) async throws -> Int {
        var written = 0
        for capture in try await store.ecgCaptures(deviceId: deviceId)
        where capture.rhythmModelVersion != EcgRhythmClassifier.modelVersion(pWaveScore: capture.pWaveScore) {
            guard let result = try await classify(store: store, capture: capture) else { continue }
            if try await store.saveEcgRhythm(basis: capture, rhythmClass: result.rhythm.rawValue,
                                             confidence: result.confidence, modelVersion: result.modelVersion) {
                written += 1
            }
        }
        return written
    }

    /// The result for one stored capture, or nil when its waveform is no longer all there. Also what the
    /// detail screen reads the reason from.
    /// Kotlin twin: `EcgRhythmPass.classify`.
    public static func classify(store: WhoopStore, capture: EcgCaptureRow) async throws -> EcgRhythmResult? {
        // The row alone settles these, without reading the waveform.
        if capture.sampleRateHz == nil || capture.usableSeconds < EcgRhythmClassifier.minUsableSeconds {
            return EcgRhythmClassifier.classify(stretches: [], usableSeconds: capture.usableSeconds,
                                                calibrated: capture.sampleRateHz != nil,
                                                pWaveScore: capture.pWaveScore)
        }
        guard let analysis = try await EcgCaptureAnalyzer.load(store: store, capture: capture),
              analysis.samples.count == capture.sampleCount else { return nil }
        return EcgRhythmClassifier.classify(stretches: analysis.rrStretches, usableSeconds: capture.usableSeconds,
                                            calibrated: true, pWaveScore: capture.pWaveScore)
    }

    /// The captures that have earned a notification and have not had it, oldest first.
    public static func alertCandidates(_ captures: [EcgCaptureRow], now: Int) -> [EcgCaptureRow] {
        captures.filter {
            $0.rhythmClass == EcgRhythmClass.possibleAfib.rawValue
                && ($0.rhythmConfidence ?? 0) >= EcgRhythmClassifier.alertThreshold
                && $0.rhythmAlertedAt == nil
                && now - $0.endTs <= alertMaxAgeSeconds
        }
        .sorted { $0.startTs < $1.startTs }
    }
}
