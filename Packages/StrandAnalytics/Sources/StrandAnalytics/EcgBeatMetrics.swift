import Foundation
import WhoopProtocol
import WhoopStore

// MARK: - Per-capture pulse arrival time and morphology
//
// Joins the capture pass to the two pure analyses and writes `ecgCapture`'s pulse and morphology columns.
// The viewer calls the same functions, so what it draws is what was stored.
// Kotlin twin: `com.noop.analytics.EcgBeatMetrics`.

public enum EcgBeatMetrics {
    /// A v26 window holds one base code and this many deltas.
    private static let deltasPerWindow = 24
    private static let ticksPerSecond = 32_768.0
    private static let leadSeconds = 2
    private static let tailSeconds = 3
    private static let windowLimit = 200_000
    /// Largest distance of one ECG record's clock from its run's fitted clock. Real captures reach 0.016 s.
    private static let maxClockDeviationSeconds = 0.050

    /// The usable, contiguous stretches of a capture with the beats inside each.
    /// Kotlin twin: `EcgBeatMetrics.stretches`.
    public static func stretches(_ analysis: EcgCaptureAnalysis) -> [EcgStretch] {
        var out = [EcgStretch]()
        var from: Int?
        var to = 0
        var next = 0
        // Kotlin twin: `EcgBeatMetrics.flush`.
        func flush() {
            guard let start = from else { return }
            var peaks = [Int]()
            while next < analysis.peaks.count && analysis.peaks[next] < to {
                if analysis.peaks[next] >= start { peaks.append(analysis.peaks[next] - start) }
                next += 1
            }
            out.append(EcgStretch(samples: analysis.samples[start..<to].map { Double($0) }, peaks: peaks))
            from = nil
        }
        for span in analysis.spans {
            if span.startsRun || !span.quality.isUsable { flush() }
            if !span.quality.isUsable { continue }
            if from == nil { from = span.start }
            to = span.start + span.count
        }
        flush()
        return out
    }

    /// Nil when the capture is uncalibrated or holds too few alike beats.
    /// Kotlin twin: `EcgBeatMetrics.morphology`.
    public static func morphology(_ analysis: EcgCaptureAnalysis) -> EcgMorphology? {
        guard let rate = analysis.calibration.rateHz else { return nil }
        return EcgMorphologyAnalyzer.analyze(stretches: stretches(analysis), rateHz: rate)
    }

    /// Wall-clock seconds of the R peaks in usable records. Each run's sample clock is fitted to its
    /// records' times, leaving the strap's part-filled start and stop records out of the fit.
    /// `wallTimes` are those of `EcgRateCalibrator.runs(records)` flattened, one per span. Nil when a record
    /// used in a fit is too far from it to trust the beat times.
    /// Kotlin twin: `EcgBeatMetrics.rTimes`.
    static func rTimes(_ analysis: EcgCaptureAnalysis, wallTimes: [Double]) -> [Double]? {
        guard let rate = analysis.calibration.rateHz, wallTimes.count == analysis.spans.count else { return [] }
        let lengths = analysis.spans.map { $0.count }.filter { $0 > 0 }.sorted()
        let typical = lengths.isEmpty ? 0 : lengths[lengths.count / 2]
        var out = [Double]()
        var first = 0
        var next = 0
        while first < analysis.spans.count {
            var last = first + 1
            while last < analysis.spans.count && !analysis.spans[last].startsRun { last += 1 }
            let base = analysis.spans[first].start
            var offsets = [Double]()
            var sum = 0.0
            for i in first..<last where analysis.spans[i].count * 10 >= typical * 9 {
                let offset = wallTimes[i] - Double(analysis.spans[i].start - base) / rate
                offsets.append(offset)
                sum += offset
            }
            let count = offsets.count
            for offset in offsets where abs(offset - sum / Double(count)) > maxClockDeviationSeconds { return nil }
            for i in first..<last {
                let span = analysis.spans[i]
                while next < analysis.peaks.count && analysis.peaks[next] < span.start + span.count {
                    if count > 0 && span.quality.isUsable && analysis.peaks[next] >= span.start {
                        out.append(sum / Double(count) + Double(analysis.peaks[next] - base) / rate)
                    }
                    next += 1
                }
            }
            first = last
        }
        return out
    }

    /// Windows that can be placed in time, and whether none can only for want of a sub-second.
    /// Kotlin twin: `EcgBeatMetrics.opticalWindows`.
    static func opticalWindows(_ stored: [PpgWaveformSample],
                               subseconds: [Int: Int]) -> (windows: [EcgOpticalWindow], untimed: Bool) {
        var out = [EcgOpticalWindow]()
        var untimed = false
        for sample in stored {
            // A clamped delta loses level for the rest of the window, so such a window is dropped.
            guard sample.samples.count == deltasPerWindow, !sample.samples.contains(where: isSaturatedPpgDelta),
                  let values = ppgWaveformAbsolute(baseCode: sample.baseCode, deltas: sample.samples) else { continue }
            guard let word = subseconds[sample.ts], word >= 0, Double(word) < ticksPerSecond else {
                untimed = true
                continue
            }
            out.append(EcgOpticalWindow(time: Double(sample.ts) + Double(word) / ticksPerSecond,
                                        values: values.map { Double($0) }, burst: sample.burstIndex))
        }
        return (out, untimed && out.isEmpty)
    }

    /// Pulse arrival time of one analysed capture, from whatever optical windows are still stored.
    /// Kotlin twin: `EcgBeatMetrics.pulseArrival`.
    public static func pulseArrival(store: WhoopStore, capture: EcgCaptureRow,
                                    analysis: EcgCaptureAnalysis) async throws -> EcgPulseArrivalResult {
        let from = capture.startTs - leadSeconds
        let to = capture.endTs + tailSeconds
        let stored = try await store.ppgWaveformSamples(deviceId: capture.deviceId, from: from, to: to,
                                                        limit: windowLimit)
        if stored.isEmpty { return refusal(.noOptical) }
        var subseconds = [Int: Int]()
        for row in try await store.deviceMetricSamples(deviceId: capture.deviceId, kind: .ppgWindowSubsecond,
                                                       from: from, to: to) {
            subseconds[row.ts] = Int(row.value)
        }
        let optical = opticalWindows(stored, subseconds: subseconds)
        if optical.windows.isEmpty { return refusal(optical.untimed ? .noSubsecond : .tooFewWindows) }
        // The ECG record times, in the corrected wall clock the rows are keyed by.
        let key = { (record: EcgRecord) in UInt64(record.sequence) << 32 | UInt64(record.strapSeconds) }
        var wall = [UInt64: Double]()
        var records = [EcgRecord]()
        for row in try await store.ecgWaveformRecords(deviceId: capture.deviceId, from: capture.startTs,
                                                      to: capture.endTs, limit: EcgCaptureAnalyzer.maxRecords) {
            guard let record = EcgRecord.fromStoredR16(row.record) else { continue }
            records.append(record)
            wall[key(record)] = Double(row.ts) + Double(record.subseconds) / ticksPerSecond
        }
        let times = EcgRateCalibrator.runs(records).flatMap { $0 }.compactMap { wall[key($0)] }
        guard let beats = rTimes(analysis, wallTimes: times) else { return refusal(.irregularTiming) }
        return EcgPulseArrival.analyze(rTimes: beats, rrMs: analysis.rrMs, windows: optical.windows)
    }

    /// Kotlin twin: `EcgBeatMetrics.refusal`.
    private static func refusal(_ status: EcgPulseArrivalStatus) -> EcgPulseArrivalResult {
        EcgPulseArrivalResult(status: status, opticalRateHz: nil, meanMs: nil, sdMs: nil,
                              beatsUsed: 0, beatsEligible: 0)
    }

    /// `capture` with its pulse and morphology columns computed from `analysis`; unchanged when uncalibrated.
    /// Kotlin twin: `EcgBeatMetrics.filled`.
    static func filled(store: WhoopStore, capture: EcgCaptureRow,
                       analysis: EcgCaptureAnalysis) async throws -> EcgCaptureRow {
        guard capture.sampleRateHz != nil else { return capture }
        let pulse = try await pulseArrival(store: store, capture: capture, analysis: analysis)
        let beat = morphology(analysis)
        var row = capture
        row.pttMeanMs = pulse.meanMs
        row.pttSdMs = pulse.sdMs
        row.prMs = beat?.prMs
        row.qrsMs = beat?.qrsMs
        row.qtMs = beat?.qtMs
        row.qtcMs = beat?.qtcFridericiaMs
        row.pWaveScore = beat?.pWaveScore
        return row
    }

    /// Retry the pulse arrival of a recent, settled capture whose optical windows may have arrived since.
    /// Kotlin twin: `EcgBeatMetrics.update`.
    public static func update(store: WhoopStore, capture: EcgCaptureRow, now: Int) async throws {
        guard capture.sampleRateHz != nil, capture.pttMeanMs == nil,
              now - capture.endTs <= EcgCaptureAnalyzer.retrySeconds,
              try await !store.ppgWaveformSamples(deviceId: capture.deviceId, from: capture.startTs,
                                                  to: capture.endTs, limit: 1).isEmpty,
              let analysis = try await EcgCaptureAnalyzer.load(store: store, capture: capture) else { return }
        try await store.saveEcgBeatMetrics(try await filled(store: store, capture: capture, analysis: analysis))
    }
}
