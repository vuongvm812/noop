import Foundation

// MARK: - ECG records as samples + timing, and the grouping of records into captures
//
// One shape for the two ECG record layouts, so analysis and the waveform viewer do not care whether a
// record came off the live channel (R17) or the history offload (R16). Wire structure only: no sample
// rate, no volts per count and nothing clinical (docs/PROTOCOL_ECG.md).
// Kotlin twin: `com.noop.protocol.EcgRecord` / `EcgCaptureAssembler`.

public enum EcgRecordKind: String, Equatable, Sendable {
    /// Flash-banked raw record, 18-bit samples.
    case r16
    /// Live filtered record, 16-bit samples.
    case r17
}

/// One ECG record reduced to what analysis reads.
public struct EcgRecord: Equatable, Sendable {
    /// Per-sample flag bit 0: the R16 slot's flag 6. Always clear on R17.
    public static let sampleFlag6: UInt8 = 0x01
    /// Per-sample flag bit 1: the R16 slot's flag 7 (slow lead-state stream). Always clear on R17.
    public static let sampleFlag7: UInt8 = 0x02

    public let kind: EcgRecordKind
    public let sequence: UInt32
    public let strapSeconds: UInt32
    /// 1/32768 s.
    public let subseconds: UInt16
    public let samples: [Int32]
    /// One entry per sample, bits `sampleFlag6` / `sampleFlag7`.
    public let sampleFlags: [UInt8]
    public let qualityRaw: UInt8
    /// Electrode presence, flags bit 3.
    public let contact: Bool
    public let unreadableRaw: UInt8
    /// The strap's averaged HR byte; 0 when it has none.
    public let averageHR: UInt8
    public let liveHR: UInt8
    /// R16 lead-off diagnostics, verbatim; nil / empty on R17.
    public let leadsOffCount: UInt8?
    public let leadsOffI: [UInt16]
    public let leadsOffQ: [UInt16]

    public init(kind: EcgRecordKind, sequence: UInt32, strapSeconds: UInt32, subseconds: UInt16,
                samples: [Int32], sampleFlags: [UInt8], qualityRaw: UInt8, contact: Bool,
                unreadableRaw: UInt8, averageHR: UInt8, liveHR: UInt8, leadsOffCount: UInt8? = nil,
                leadsOffI: [UInt16] = [], leadsOffQ: [UInt16] = []) {
        self.kind = kind
        self.sequence = sequence
        self.strapSeconds = strapSeconds
        self.subseconds = subseconds
        self.samples = samples
        self.sampleFlags = sampleFlags
        self.qualityRaw = qualityRaw
        self.contact = contact
        self.unreadableRaw = unreadableRaw
        self.averageHR = averageHR
        self.liveHR = liveHR
        self.leadsOffCount = leadsOffCount
        self.leadsOffI = leadsOffI
        self.leadsOffQ = leadsOffQ
    }

    /// The record's own clock in seconds.
    public var time: Double { Double(strapSeconds) + Double(subseconds) / 32768.0 }

    public init(_ r: LabradorR16) {
        var flags = [UInt8]()
        flags.reserveCapacity(r.sampleTags.count)
        for tag in r.sampleTags { flags.append((tag >> 6) & 0x03) }
        self.init(kind: .r16, sequence: r.sequence, strapSeconds: r.strapSeconds, subseconds: r.subseconds,
                  samples: r.samples, sampleFlags: flags, qualityRaw: r.signalQualityRaw,
                  contact: r.presence, unreadableRaw: r.unreadable.raw, averageHR: r.averageHR,
                  liveHR: r.liveHR, leadsOffCount: r.leadsOffCountRaw, leadsOffI: r.leadsOffIRaw,
                  leadsOffQ: r.leadsOffQRaw)
    }

    public init(_ r: LabradorR17) {
        self.init(kind: .r17, sequence: r.sequence, strapSeconds: r.strapSeconds, subseconds: r.subseconds,
                  samples: r.samples.map { Int32($0) },
                  sampleFlags: [UInt8](repeating: 0, count: r.samples.count),
                  qualityRaw: r.signalQualityRaw, contact: r.presence, unreadableRaw: r.unreadable.raw,
                  averageHR: r.averageHR, liveHR: r.liveHR)
    }

    /// Decode one stored `ecgWaveformSample.record` (the R16 inner bytes).
    /// Kotlin twin: `EcgRecord.fromStoredR16`.
    public static func fromStoredR16(_ inner: [UInt8]) -> EcgRecord? {
        Whoop5Ecg.parseR16(inner: inner).map { EcgRecord($0) }
    }
}

/// The one rule that says which stored records belong to the same reading: neighbouring record seconds
/// no more than `maxGapSeconds` apart. `WhoopStore.lastEcgCapture` and the capture analysis both use it.
public enum EcgCaptureAssembler {
    public static let maxGapSeconds = 10

    /// Kotlin twin: `EcgCaptureAssembler.sameCapture`.
    public static func sameCapture(earlierTs: Int, laterTs: Int, maxGapSeconds: Int = maxGapSeconds) -> Bool {
        laterTs - earlierTs <= maxGapSeconds
    }

    /// Index ranges of each capture in `timestamps`, which must be in ascending order.
    /// Kotlin twin: `EcgCaptureAssembler.groups`.
    public static func groups(timestamps: [Int], maxGapSeconds: Int = maxGapSeconds) -> [Range<Int>] {
        guard !timestamps.isEmpty else { return [] }
        var out = [Range<Int>]()
        var start = 0
        for i in 1..<timestamps.count where !sameCapture(earlierTs: timestamps[i - 1], laterTs: timestamps[i],
                                                         maxGapSeconds: maxGapSeconds) {
            out.append(start..<i)
            start = i
        }
        out.append(start..<timestamps.count)
        return out
    }
}
