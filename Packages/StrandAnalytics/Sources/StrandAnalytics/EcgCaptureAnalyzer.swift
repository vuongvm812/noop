import Foundation
import WhoopProtocol
import WhoopStore

// MARK: - Keeping `ecgCapture` in step with the banked records
//
// Run after a history offload has persisted, and before showing captures. Idempotent: an unchanged,
// settled capture is not read again, and an unchanged result is not rewritten. Refreshes run one at a time.
// Kotlin twin: `com.noop.analytics.EcgCaptureAnalyzer`.

public enum EcgCaptureAnalyzer {
    /// A capture refused for want of agreeing reference HR is retried this long, while its reference
    /// R-R may still be arriving.
    public static let retrySeconds = 7 * 86_400
    /// Only this many stored records of a capture, from its start, are decoded and analysed.
    public static let maxRecords = 600
    private static let retryStatuses: Set<String> = [
        EcgRateStatus.noReference.rawValue, EcgRateStatus.referencesDisagree.rawValue,
        EcgRateStatus.beatsDisagree.rawValue,
    ]
    private static let queue = EcgRefreshQueue()
    /// Slack around the record seconds when reading the reference R-R.
    private static let rrLeadSeconds = 2
    private static let rrTailSeconds = 3

    /// Returns how many capture rows were written.
    /// Kotlin twin: `EcgCaptureAnalyzer.refresh`.
    @discardableResult
    public static func refresh(store: WhoopStore, deviceId: String,
                               now: Int = Int(Date().timeIntervalSince1970)) async throws -> Int {
        try await queue.runSerialized({ try await refreshNow(store: store, deviceId: deviceId, now: now) })
    }

    /// `refresh`, then the rhythm pass. Only for a wearer who has accepted the rhythm consent: without it
    /// no rhythm result is computed.
    /// Kotlin twin: `EcgCaptureAnalyzer.refreshWithRhythm`.
    @discardableResult
    public static func refreshWithRhythm(store: WhoopStore, deviceId: String,
                                         now: Int = Int(Date().timeIntervalSince1970)) async throws -> Int {
        try await queue.runSerialized({
            let written = try await refreshNow(store: store, deviceId: deviceId, now: now)
            try await EcgRhythmPass.run(store: store, deviceId: deviceId)
            return written
        })
    }

    /// Kotlin twin: `EcgCaptureAnalyzer.refreshNow`.
    private static func refreshNow(store: WhoopStore, deviceId: String, now: Int) async throws -> Int {
        let timestamps = try await store.ecgRecordTimestamps(deviceId: deviceId)
        if timestamps.isEmpty { return 0 }
        let existing = try await store.ecgCaptures(deviceId: deviceId, limit: timestamps.count + 1_000)
        var written = 0
        for group in EcgCaptureAssembler.groups(timestamps: timestamps) {
            let start = timestamps[group.lowerBound]
            let end = timestamps[group.upperBound - 1]
            let overlapping = existing.filter { $0.startTs <= end && $0.endTs >= start }
            let same = overlapping.first { $0.startTs == start }
            if let same, overlapping.count == 1, same.endTs == end, same.recordCount == group.count,
               same.analysisVersion == EcgCaptureAnalysis.analysisVersion,
               !(same.sampleRateHz == nil && retryStatuses.contains(same.rateStatus) && now - end <= retrySeconds) {
                try await EcgBeatMetrics.update(store: store, capture: same, now: now)
                continue
            }
            // Retention has eaten the front of this reading: the stored row describes more than is left.
            if overlapping.contains(where: { $0.startTs < start && $0.recordCount > group.count }) { continue }

            let records = try await records(store: store, deviceId: deviceId, from: start, to: end)
            if records.isEmpty { continue }
            let rr = try await store.ecgReferenceRr(deviceId: deviceId, from: start - rrLeadSeconds,
                                                    to: end + rrTailSeconds)
            let analysis = EcgCaptureAnalysis.analyze(records: records, referenceRrMs: rr)
            // One write carries the row with its pulse and morphology columns, so none can be left behind.
            let derived = row(deviceId: deviceId, startTs: start, endTs: end, recordCount: group.count,
                              analysis: analysis)
            let fresh = try await EcgBeatMetrics.filled(store: store, capture: derived, analysis: analysis)
            if try await store.saveDerivedEcgCapture(fresh, replacingStartTs: overlapping.map(\.startTs)) {
                written += 1
                // The HRV columns describe the row just written, from the same analysis.
                if case .reading(let hrv) = EcgHrv.compute(analysis) {
                    try await store.saveEcgHrv(deviceId: deviceId, startTs: start, recordCount: group.count,
                                               rmssd: hrv.rmssd, sdnn: hrv.sdnn, beats: hrv.beats)
                }
            }
        }
        return written
    }

    /// Kotlin twin: `EcgCaptureAnalyzer.row`.
    public static func row(deviceId: String, startTs: Int, endTs: Int, recordCount: Int,
                           analysis: EcgCaptureAnalysis) -> EcgCaptureRow {
        EcgCaptureRow(deviceId: deviceId, startTs: startTs, endTs: endTs, recordCount: recordCount,
                      sampleCount: analysis.samples.count, sampleRateHz: analysis.calibration.rateHz,
                      rateConfidence: analysis.calibration.confidence,
                      rateStatus: analysis.calibration.status.rawValue, quality: analysis.quality,
                      usableSeconds: analysis.usableSeconds, beatCount: analysis.beatCount,
                      meanHr: analysis.meanHr, analysisVersion: EcgCaptureAnalysis.analysisVersion)
    }

    /// The samples, beats and quality of one stored capture, or nil once retention has dropped its records.
    /// The calibration is the stored row's, so the result cannot disagree with it.
    public static func load(store: WhoopStore, capture: EcgCaptureRow) async throws -> EcgCaptureAnalysis? {
        let records = try await records(store: store, deviceId: capture.deviceId, from: capture.startTs,
                                        to: capture.endTs)
        if records.isEmpty { return nil }
        let calibration = EcgRateCalibration(
            status: EcgRateStatus(rawValue: capture.rateStatus) ?? .noReference, rateHz: capture.sampleRateHz,
            confidence: capture.rateConfidence, timingRateHz: EcgRateCalibrator.timing(records).estimate?.rateHz,
            waveformHr: nil, strapHr: nil, rrHr: nil)
        return EcgCaptureAnalysis.analyze(records: records, calibration: calibration)
    }

    private static func records(store: WhoopStore, deviceId: String, from: Int,
                                to: Int) async throws -> [EcgRecord] {
        try await store.ecgWaveformRecords(deviceId: deviceId, from: from, to: to, limit: maxRecords)
            .compactMap { EcgRecord.fromStoredR16($0.record) }
    }
}

/// Runs one operation at a time. Actor isolation alone does not, since an actor is re-entered at every await.
private actor EcgRefreshQueue {
    private var tail: Task<Void, Never>?

    func runSerialized<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        let previous = tail
        let task = Task<T, Error> {
            await previous?.value
            return try await operation()
        }
        tail = Task { _ = await task.result }
        return try await task.value
    }
}
