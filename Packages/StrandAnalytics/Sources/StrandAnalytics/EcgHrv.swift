import Foundation

// MARK: - Spot HRV from one ECG capture
//
// The R-R intervals of a calibrated capture, which exist only inside its usable stretches, through the
// same cleaning as every other HRV figure. A 60 s spot reading, not comparable to overnight HRV, and not
// a medical measurement. Kotlin twin: `com.noop.analytics.EcgHrv`.

public enum EcgHrv {
    /// Less usable signal than this is refused, however many beats it holds.
    public static let minUsableSeconds = 30.0

    public enum Refusal: String, Equatable, Sendable {
        /// The capture has no accepted sample rate, so it has no time base.
        case uncalibrated
        case tooLittleSignal = "too_little_signal"
        /// Fewer than `HRVAnalyzer.minBeats` intervals survived cleaning.
        case tooFewBeats = "too_few_beats"
        /// Cleaning dropped more than the spot ceiling.
        case tooNoisy = "too_noisy"
    }

    public struct Reading: Equatable, Sendable {
        public let rmssd: Double
        public let sdnn: Double
        public let meanHr: Double
        /// Clean intervals used.
        public let beats: Int
        public let usableSeconds: Double

        public init(rmssd: Double, sdnn: Double, meanHr: Double, beats: Int, usableSeconds: Double) {
            self.rmssd = rmssd
            self.sdnn = sdnn
            self.meanHr = meanHr
            self.beats = beats
            self.usableSeconds = usableSeconds
        }
    }

    public enum Outcome: Equatable, Sendable {
        case reading(Reading)
        case refused(Refusal)
    }

    /// Kotlin twin: `EcgHrv.compute`.
    public static func compute(_ analysis: EcgCaptureAnalysis) -> Outcome {
        guard analysis.calibration.isCalibrated else { return .refused(.uncalibrated) }
        return fromIntervals(rrMs: analysis.rrMs, follows: analysis.rrFollows, usableSeconds: analysis.usableSeconds)
    }

    /// `follows[i]` is true when `rrMs[i]` starts on the beat `rrMs[i - 1]` ended on. No successive
    /// difference is taken across a break between two stretches.
    /// Kotlin twin: `EcgHrv.fromIntervals`.
    public static func fromIntervals(rrMs: [Double], follows: [Bool], usableSeconds: Double) -> Outcome {
        guard usableSeconds >= minUsableSeconds else { return .refused(.tooLittleSignal) }
        // A zero marks each break: the range filter removes it, and the gap-aware statistics then skip
        // the difference across it, as they do for any other removed beat.
        var series = [Double]()
        for (i, interval) in rrMs.enumerated() {
            if i > 0 && !(i < follows.count && follows[i]) { series.append(0) }
            series.append(interval)
        }
        let clean = HRVAnalyzer.cleanRRGapAware(series)
        guard clean.nn.count >= HRVAnalyzer.minBeats else { return .refused(.tooFewBeats) }
        let rejected = 1.0 - Double(clean.nn.count) / Double(rrMs.count)
        guard rejected <= HRVAnalyzer.defaultSpotMaxRejectedFraction else { return .refused(.tooNoisy) }
        guard let rmssd = HRVAnalyzer.rmssdGapAware(clean.nn, clean.contiguous),
              let sdnn = HRVAnalyzer.sdnnRaw(clean.nn) else { return .refused(.tooFewBeats) }
        var sum = 0.0
        for v in clean.nn { sum += v }
        return .reading(Reading(rmssd: rmssd, sdnn: sdnn, meanHr: 60000.0 / (sum / Double(clean.nn.count)),
                                beats: clean.nn.count, usableSeconds: usableSeconds))
    }
}
