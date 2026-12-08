import Foundation
import WhoopProtocol

// MARK: - One capture, analysed
//
// The pure whole-capture pass: calibration, beats, per-record quality and the summary the `ecgCapture`
// table stores. The viewer and later analyses read the same result, so a beat index and a quality span
// always refer to the same concatenated sample array.
// Kotlin twin: `com.noop.analytics.EcgCaptureAnalysis`.

public struct EcgCaptureAnalysis: Equatable, Sendable {
    /// Bumped whenever the numbers this produces change, so stored captures are recomputed.
    public static let analysisVersion = 3

    public struct Span: Equatable, Sendable {
        /// First sample of the record in `samples`.
        public let start: Int
        public let count: Int
        public let quality: EcgRecordQuality
        /// True when the samples do not follow on from the previous record.
        public let startsRun: Bool

        public init(start: Int, count: Int, quality: EcgRecordQuality, startsRun: Bool) {
            self.start = start
            self.count = count
            self.quality = quality
            self.startsRun = startsRun
        }
    }

    public let calibration: EcgRateCalibration
    /// Every sample of the capture in order, uncalibrated amplitude.
    public let samples: [Int32]
    public let spans: [Span]
    /// Beat positions in `samples`; empty when uncalibrated.
    public let peaks: [Int]
    /// Intervals between neighbouring beats of the same usable stretch; empty when uncalibrated.
    public let rrMs: [Double]
    /// Per entry of `rrMs`: true when it starts on the beat the entry before it ended on.
    public let rrFollows: [Bool]
    /// `rrMs` split by usable stretch, so no successive difference is taken across a gap.
    public var rrStretches: [[Double]] {
        var out = [[Double]]()
        for (i, rr) in rrMs.enumerated() {
            if i > 0, i < rrFollows.count, rrFollows[i] { out[out.count - 1].append(rr) } else { out.append([rr]) }
        }
        return out
    }
    /// Mean record score, 0...1.
    public let quality: Double
    public let usableSeconds: Double
    public let beatCount: Int?
    public let meanHr: Double?

    public init(calibration: EcgRateCalibration, samples: [Int32], spans: [Span], peaks: [Int], rrMs: [Double],
                quality: Double, usableSeconds: Double, beatCount: Int?, meanHr: Double?, rrFollows: [Bool] = []) {
        self.rrFollows = rrFollows
        self.calibration = calibration
        self.samples = samples
        self.spans = spans
        self.peaks = peaks
        self.rrMs = rrMs
        self.quality = quality
        self.usableSeconds = usableSeconds
        self.beatCount = beatCount
        self.meanHr = meanHr
    }

    public static func analyze(records: [EcgRecord], referenceRrMs: [Double]) -> EcgCaptureAnalysis {
        analyze(records: records,
                calibration: EcgRateCalibrator.calibrate(records: records, referenceRrMs: referenceRrMs))
    }

    /// Everything after calibration, for a caller that already holds one.
    public static func analyze(records: [EcgRecord], calibration: EcgRateCalibration) -> EcgCaptureAnalysis {
        var samples = [Int32]()
        var spans = [Span]()
        var peaks = [Int]()
        var rr = [Double]()
        var follows = [Bool]()
        var scoreSum = 0.0
        var usable = 0.0
        var scored = 0
        for run in EcgRateCalibrator.runs(records) {
            let runStart = samples.count
            for record in run { samples.append(contentsOf: record.samples) }
            // Beat positions and confidences relative to the run.
            var found = [Int]()
            var confidences = [Double]()
            if let rate = calibration.rateHz {
                var at = 0
                var next = 0
                for segment in EcgRateCalibrator.usableSegments(run) {
                    while next < segment.lowerBound {
                        at += run[next].samples.count
                        next += 1
                    }
                    let beats = EcgBeatDetector.detect(samples: EcgRateCalibrator.signal(Array(run[segment])),
                                                       rateHz: rate)
                    for p in beats.peaks { found.append(at + p) }
                    confidences.append(contentsOf: beats.confidences)
                    rr.append(contentsOf: beats.rrMs)
                    for i in beats.rrMs.indices { follows.append(i > 0) }
                }
                for p in found { peaks.append(runStart + p) }
            }
            var offset = 0
            // Peaks are ascending, so one index walks them across the run's records.
            var k = 0
            for (i, record) in run.enumerated() {
                let end = offset + record.samples.count
                var sum = 0.0
                var count = 0
                while k < found.count && found[k] < end {
                    sum += confidences[k]
                    count += 1
                    k += 1
                }
                let quality = EcgQuality.score(record, beatConfidence: count > 0 ? sum / Double(count) : nil)
                spans.append(Span(start: runStart + offset, count: record.samples.count, quality: quality,
                                  startsRun: i == 0))
                scoreSum += quality.score
                scored += 1
                if quality.isUsable {
                    usable += EcgQuality.seconds(record, timingRateHz: calibration.timingRateHz)
                }
                offset = end
            }
        }
        var kept = 0.0
        var keptCount = 0
        for interval in rr where interval >= 270 && interval <= 2000 {
            kept += interval
            keptCount += 1
        }
        return EcgCaptureAnalysis(
            calibration: calibration, samples: samples, spans: spans, peaks: peaks, rrMs: rr,
            quality: scored > 0 ? scoreSum / Double(scored) : 0,
            usableSeconds: usable,
            beatCount: calibration.isCalibrated ? peaks.count : nil,
            meanHr: keptCount > 0 ? 60000.0 / (kept / Double(keptCount)) : nil,
            rrFollows: follows)
    }
}

/// What a capture in progress looks like so far, from the live R17 records.
public struct EcgLiveSnapshot: Equatable, Sendable {
    /// Score of the newest record, 0...1.
    public let quality: Double
    public let coaching: EcgCoaching
    /// Nil until enough records have arrived to measure a rate. Provisional: no cross-check has run.
    public let beatCount: Int?
    public let usableSeconds: Double
    public let recordCount: Int

    public init(quality: Double, coaching: EcgCoaching, beatCount: Int?, usableSeconds: Double,
                recordCount: Int) {
        self.quality = quality
        self.coaching = coaching
        self.beatCount = beatCount
        self.usableSeconds = usableSeconds
        self.recordCount = recordCount
    }

    public static let empty = EcgLiveSnapshot(quality: 0, coaching: .waiting, beatCount: nil,
                                              usableSeconds: 0, recordCount: 0)

    public static func of(_ records: [EcgRecord]) -> EcgLiveSnapshot {
        guard let latest = records.last else { return .empty }
        let hadContact = records.dropLast().contains { $0.contact }
        let rate = EcgRateCalibrator.timing(records).estimate?.rateHz
        var beats: Int?
        if let rate, rate >= EcgBeatDetector.minRateHz {
            var count = 0
            for run in EcgRateCalibrator.runs(records) {
                for segment in EcgRateCalibrator.usableSegments(run) {
                    count += EcgBeatDetector.detect(samples: EcgRateCalibrator.signal(Array(run[segment])),
                                                    rateHz: rate).peaks.count
                }
            }
            beats = count
        }
        var usable = 0.0
        for record in records where EcgQuality.score(record).isUsable {
            usable += EcgQuality.seconds(record, timingRateHz: rate)
        }
        return EcgLiveSnapshot(quality: EcgQuality.score(latest).score,
                               coaching: EcgQuality.coaching(latest: latest, hadContact: hadContact),
                               beatCount: beats, usableSeconds: usable, recordCount: records.count)
    }
}
