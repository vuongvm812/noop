import Foundation
import WhoopProtocol

// MARK: - ECG sample-rate calibration
//
// The strap states no sample rate (docs/PROTOCOL_ECG.md), so it is MEASURED per capture from the
// records' own clock and then checked against heart rate obtained another way. A rate is accepted only
// when that check agrees; otherwise the capture is uncalibrated and nothing downstream may use a time
// base for it. Kotlin twin: `com.noop.analytics.EcgRateCalibrator`.

public enum EcgRateStatus: String, Equatable, Sendable {
    case calibrated
    /// Not enough consecutive records to measure a rate.
    case tooFewRecords = "too_few_records"
    /// The record clock does not advance steadily with the sample count.
    case irregularTiming = "irregular_timing"
    /// Neither the strap's averaged HR nor concurrent R-R intervals are available.
    case noReference = "no_reference"
    /// The two heart-rate references disagree with each other.
    case referencesDisagree = "references_disagree"
    /// Too few beats found in the waveform to compare.
    case tooFewBeats = "too_few_beats"
    /// Heart rate from the waveform at the measured rate disagrees with a reference.
    case beatsDisagree = "beats_disagree"
}

/// What the record clock alone says.
public struct EcgTimingEstimate: Equatable, Sendable {
    public let rateHz: Double
    /// 0...1.
    public let confidence: Double
    /// Mean distance in seconds between each record's clock and the clock the rate predicts.
    public let residualSeconds: Double

    public init(rateHz: Double, confidence: Double, residualSeconds: Double) {
        self.rateHz = rateHz
        self.confidence = confidence
        self.residualSeconds = residualSeconds
    }
}

public struct EcgRateCalibration: Equatable, Sendable {
    public let status: EcgRateStatus
    /// Nil unless `status` is `.calibrated`.
    public let rateHz: Double?
    /// 0...1; 0 when uncalibrated.
    public let confidence: Double
    /// The record-clock estimate, kept for diagnostics even when the check rejects it.
    public let timingRateHz: Double?
    public let waveformHr: Double?
    public let strapHr: Double?
    public let rrHr: Double?

    public init(status: EcgRateStatus, rateHz: Double?, confidence: Double, timingRateHz: Double?,
                waveformHr: Double?, strapHr: Double?, rrHr: Double?) {
        self.status = status
        self.rateHz = rateHz
        self.confidence = confidence
        self.timingRateHz = timingRateHz
        self.waveformHr = waveformHr
        self.strapHr = strapHr
        self.rrHr = rrHr
    }

    public var isCalibrated: Bool { status == .calibrated }
}

public enum EcgRateCalibrator {
    /// Largest relative disagreement between two heart rates that still counts as agreement.
    public static let hrTolerance = 0.10
    public static let minRrBeats = 8
    public static let minWaveformIntervals = 5
    private static let maxRecordStepSeconds = 5.0
    private static let maxResidualSeconds = 0.5

    /// Records in clock order, split wherever one does not follow its predecessor: a sequence step other
    /// than the capture's usual one, or a clock that goes back or jumps. Samples are only contiguous
    /// inside one run.
    /// Kotlin twin: `EcgRateCalibrator.runs`.
    public static func runs(_ records: [EcgRecord]) -> [[EcgRecord]] {
        let sorted = records.sorted { a, b in
            a.time != b.time ? a.time < b.time : a.sequence < b.sequence
        }
        guard sorted.count > 1 else { return sorted.isEmpty ? [] : [sorted] }
        var counts = [UInt32: Int]()
        for i in 1..<sorted.count {
            let step = sorted[i].sequence &- sorted[i - 1].sequence
            if step > 0 && step < 1000 { counts[step, default: 0] += 1 }
        }
        var usual: UInt32 = 1
        var best = 0
        for (step, count) in counts where count > best || (count == best && step < usual) {
            usual = step
            best = count
        }
        var out = [[sorted[0]]]
        for i in 1..<sorted.count {
            let dt = sorted[i].time - sorted[i - 1].time
            let step = sorted[i].sequence &- sorted[i - 1].sequence
            if step == usual && dt >= 0 && dt <= maxRecordStepSeconds {
                out[out.count - 1].append(sorted[i])
            } else {
                out.append([sorted[i]])
            }
        }
        return out
    }

    /// A run without the strap's start-up and stop records, which hold few or no samples for a whole
    /// second of clock and would bias the rate. `typical` is the capture's median record length.
    /// Kotlin twin: `EcgRateCalibrator.trimmedForTiming`.
    static func trimmedForTiming(_ run: [EcgRecord], typical: Int) -> [EcgRecord] {
        var from = 0
        var to = run.count
        while from < to && run[from].samples.count * 10 < typical * 9 { from += 1 }
        while to > from && run[to - 1].samples.count * 10 < typical * 9 { to -= 1 }
        return Array(run[from..<to])
    }

    /// The stretches of a run whose records are all usable. Beats are only looked for inside them: signal
    /// without electrode contact swings between the converter's rails and would set the detector's scale.
    /// Kotlin twin: `EcgRateCalibrator.usableSegments`.
    static func usableSegments(_ run: [EcgRecord]) -> [Range<Int>] {
        var out = [Range<Int>]()
        var start: Int?
        for (i, record) in run.enumerated() {
            if EcgQuality.score(record).isUsable {
                if start == nil { start = i }
            } else if let s = start {
                out.append(s..<i)
                start = nil
            }
        }
        if let s = start { out.append(s..<run.count) }
        return out
    }

    /// Samples per second of the record clock, or nil when no run is long enough or the clock is unsteady.
    /// Kotlin twin: `EcgRateCalibrator.timing`.
    public static func timing(_ records: [EcgRecord]) -> (estimate: EcgTimingEstimate?, status: EcgRateStatus) {
        var samples = 0.0
        var seconds = 0.0
        var intervals = 0
        let lengths = records.map { $0.samples.count }.filter { $0 > 0 }.sorted()
        let typical = lengths.isEmpty ? 0 : lengths[lengths.count / 2]
        let usable = runs(records).map { trimmedForTiming($0, typical: typical) }.filter { $0.count >= 2 }
        for run in usable {
            for i in 0..<(run.count - 1) { samples += Double(run[i].samples.count) }
            seconds += run[run.count - 1].time - run[0].time
            intervals += run.count - 1
        }
        if intervals < 3 || seconds < 2.0 || samples <= 0 { return (nil, .tooFewRecords) }
        let rate = samples / seconds
        var residual = 0.0
        var points = 0
        for run in usable {
            var before = 0.0
            var offsets = [Double]()
            for record in run {
                offsets.append(record.time - run[0].time - before / rate)
                before += Double(record.samples.count)
            }
            var sum = 0.0
            for o in offsets { sum += o }
            let mean = sum / Double(offsets.count)
            for o in offsets { residual += o - mean < 0 ? mean - o : o - mean }
            points += offsets.count
        }
        residual /= Double(points)
        if residual > maxResidualSeconds { return (nil, .irregularTiming) }
        let confidence = min(1.0, Double(intervals) / 10.0) * (1.0 - residual)
        return (EcgTimingEstimate(rateHz: rate, confidence: confidence, residualSeconds: residual), .calibrated)
    }

    /// The strap's last non-zero averaged HR, when plausible.
    /// Kotlin twin: `EcgRateCalibrator.strapHr`.
    public static func strapHr(_ records: [EcgRecord]) -> Double? {
        let ordered = records.sorted { $0.time != $1.time ? $0.time < $1.time : $0.sequence < $1.sequence }
        for record in ordered.reversed() where record.averageHR >= 30 && record.averageHR <= 220 {
            return Double(record.averageHR)
        }
        return nil
    }

    /// Heart rate of the median plausible interval, or nil below `minimum` intervals.
    /// Kotlin twin: `EcgRateCalibrator.medianHr`.
    public static func medianHr(rrMs: [Double], minimum: Int) -> Double? {
        let kept = rrMs.filter { $0 >= 270 && $0 <= 2000 }.sorted()
        if kept.count < minimum || kept.isEmpty { return nil }
        let m = kept.count / 2
        let median = kept.count % 2 == 1 ? kept[m] : (kept[m - 1] + kept[m]) / 2.0
        return 60000.0 / median
    }

    /// Calibrate one capture. `referenceRrMs` are the R-R intervals the strap reported over the same
    /// window through another path (the standard 0x2A37 profile).
    /// Kotlin twin: `EcgRateCalibrator.calibrate`.
    public static func calibrate(records: [EcgRecord], referenceRrMs: [Double]) -> EcgRateCalibration {
        let strap = strapHr(records)
        let rr = medianHr(rrMs: referenceRrMs, minimum: minRrBeats)
        let (estimate, timingStatus) = timing(records)

        // Kotlin twin: `EcgRateCalibrator.refused`.
        func refused(_ status: EcgRateStatus, waveform: Double? = nil) -> EcgRateCalibration {
            EcgRateCalibration(status: status, rateHz: nil, confidence: 0, timingRateHz: estimate?.rateHz,
                               waveformHr: waveform, strapHr: strap, rrHr: rr)
        }

        guard let timing = estimate else { return refused(timingStatus) }
        let references = [strap, rr].compactMap { $0 }
        if references.isEmpty { return refused(.noReference) }
        if let a = strap, let b = rr, relativeError(a, b) > hrTolerance { return refused(.referencesDisagree) }

        var intervals = [Double]()
        for run in runs(records) {
            for segment in usableSegments(run) {
                intervals.append(contentsOf: EcgBeatDetector.detect(samples: signal(Array(run[segment])),
                                                                    rateHz: timing.rateHz).rrMs)
            }
        }
        guard let waveform = medianHr(rrMs: intervals, minimum: minWaveformIntervals) else {
            return refused(.tooFewBeats)
        }
        var worst = 0.0
        for reference in references { worst = max(worst, relativeError(waveform, reference)) }
        if worst > hrTolerance { return refused(.beatsDisagree, waveform: waveform) }

        let agreement = 1.0 - 0.5 * worst / hrTolerance
        let corroboration = references.count == 2 ? 1.0 : 0.8
        return EcgRateCalibration(status: .calibrated, rateHz: timing.rateHz,
                                  confidence: timing.confidence * agreement * corroboration,
                                  timingRateHz: timing.rateHz, waveformHr: waveform, strapHr: strap, rrHr: rr)
    }

    /// The samples of one run, concatenated.
    /// Kotlin twin: `EcgRateCalibrator.signal`.
    static func signal(_ run: [EcgRecord]) -> [Double] {
        var out = [Double]()
        for record in run { for s in record.samples { out.append(Double(s)) } }
        return out
    }

    /// Kotlin twin: `EcgRateCalibrator.relativeError`.
    private static func relativeError(_ value: Double, _ reference: Double) -> Double {
        let d = value - reference
        return (d < 0 ? -d : d) / reference
    }
}
