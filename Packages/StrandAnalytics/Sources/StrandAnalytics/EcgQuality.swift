import Foundation
import WhoopProtocol

// MARK: - ECG signal quality and capture coaching
//
// How usable a record is for finding beats. A score of the SIGNAL, not of the heart: nothing here is
// clinical. The strap's quality code, unreadable mask and lead diagnostics have no established
// thresholds, so they only ever lower a score; none of them can raise one.
// Kotlin twin: `com.noop.analytics.EcgQuality`.

public enum EcgQualityIssue: String, Equatable, Sendable, CaseIterable {
    case noSamples = "no_samples"
    case noContact = "no_contact"
    case strapNoSignal = "strap_no_signal"
    case lowAmplitude = "low_amplitude"
    case noise
    case unstable
    case flatline
    case clipping
    case artefact
    case leadChange = "lead_change"
    case weakBeats = "weak_beats"
}

public struct EcgRecordQuality: Equatable, Sendable {
    /// 0...1.
    public let score: Double
    public let issues: [EcgQualityIssue]

    public init(score: Double, issues: [EcgQualityIssue]) {
        self.score = score
        self.issues = issues
    }

    public var isUsable: Bool { score >= EcgQuality.usableScore }
}

/// What to tell the wearer during a capture.
public enum EcgCoaching: String, Equatable, Sendable {
    case waiting
    case holdClasp = "hold_clasp"
    case contactLost = "contact_lost"
    case keepStill = "keep_still"
    case good
}

public enum EcgQuality {
    public static let usableScore = 0.5

    /// `beatConfidence` is the mean confidence of the beats found inside the record, when a calibrated
    /// detector ran over it.
    /// Kotlin twin: `EcgQuality.score`.
    public static func score(_ record: EcgRecord, beatConfidence: Double? = nil) -> EcgRecordQuality {
        let n = record.samples.count
        if n == 0 { return EcgRecordQuality(score: 0, issues: [.noSamples]) }
        var issues = [EcgQualityIssue]()
        var score = 1.0
        if !record.contact {
            score = 0
            issues.append(.noContact)
        }
        if record.qualityRaw == 0 {
            score *= 0.5
            issues.append(.strapNoSignal)
        }
        if record.unreadableRaw & 0x01 != 0 {
            score *= 0.6
            issues.append(.lowAmplitude)
        }
        if record.unreadableRaw & 0x02 != 0 {
            score *= 0.5
            issues.append(.noise)
        }
        if record.unreadableRaw & 0x04 != 0 {
            score *= 0.5
            issues.append(.unstable)
        }

        // Runs of one repeated value: no signal is reaching the converter.
        let flatRun = max(8, n / 20)
        var flat = 0
        var run = 1
        for i in 1...n {
            if i < n && record.samples[i] == record.samples[i - 1] {
                run += 1
            } else {
                if run >= flatRun { flat += run }
                run = 1
            }
        }
        if flat > 0 {
            score *= 1.0 - Double(flat) / Double(n)
            issues.append(.flatline)
        }

        // Samples pinned at the converter's limit, or piling up on the record's own extremes.
        let limit: Int32 = record.kind == .r16 ? 131_071 : 32_767
        var low = record.samples[0]
        var high = record.samples[0]
        for s in record.samples {
            low = min(low, s)
            high = max(high, s)
        }
        var pinned = 0
        var extreme = 0
        for s in record.samples {
            if s >= limit || s <= -limit { pinned += 1 }
            if s == low || s == high { extreme += 1 }
        }
        var clipped = Double(pinned) / Double(n)
        if low != high && extreme > max(4, n / 25) { clipped = max(clipped, Double(extreme) / Double(n)) }
        if clipped > 0 {
            score *= 1.0 - min(1.0, clipped * 5.0)
            issues.append(.clipping)
        }

        // A record swinging across more than half of the 18-bit span is electrode or motion artefact, not a
        // heartbeat. R16 only: R17 is filtered on another scale and has not been measured.
        if record.kind == .r16 && high - low > limit {
            score *= 0.2
            issues.append(.artefact)
        }

        // Flag 7 is the slow lead-state stream. Which value means contact is not established, so only a
        // CHANGE inside one record counts.
        if let first = record.sampleFlags.first,
           record.sampleFlags.contains(where: { ($0 ^ first) & EcgRecord.sampleFlag7 != 0 }) {
            score *= 0.7
            issues.append(.leadChange)
        }

        if let confidence = beatConfidence {
            score *= 0.5 + 0.5 * confidence
            if confidence < 0.5 { issues.append(.weakBeats) }
        }
        return EcgRecordQuality(score: score, issues: issues)
    }

    /// Advice from the newest record. `hadContact` is whether any earlier record had contact.
    public static func coaching(latest: EcgRecord?, hadContact: Bool) -> EcgCoaching {
        guard let record = latest else { return .waiting }
        if !record.contact { return hadContact ? .contactLost : .holdClasp }
        return score(record).isUsable ? .good : .keepStill
    }

    /// Seconds a record covers, from the measured record-clock rate; zero when there is none.
    /// Kotlin twin: `EcgQuality.seconds`.
    public static func seconds(_ record: EcgRecord, timingRateHz: Double?) -> Double {
        guard let rate = timingRateHz, rate > 0 else { return 0 }
        return Double(record.samples.count) / rate
    }
}
