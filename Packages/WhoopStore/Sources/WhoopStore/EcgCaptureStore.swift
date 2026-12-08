import Foundation
import GRDB
import WhoopProtocol

/// One `ecgCapture` row: what NOOP derived from one banked ECG reading. The columns from `hrvRmssd`
/// to `rhythmModelVersion` come from analyses layered on top of this table; building the row leaves
/// them nil. Kotlin twin: `EcgCaptureEntity`. See docs/ECG_CAPTURES.md.
public struct EcgCaptureRow: Equatable, Sendable, Codable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "ecgCapture"

    public var deviceId: String
    /// First and last record second, wall clock.
    public var startTs: Int
    public var endTs: Int
    public var recordCount: Int
    public var sampleCount: Int
    /// Nil when the rate could not be calibrated.
    public var sampleRateHz: Double?
    public var rateConfidence: Double
    /// `EcgRateStatus` raw value.
    public var rateStatus: String
    public var quality: Double
    public var usableSeconds: Double
    public var beatCount: Int?
    public var meanHr: Double?
    public var hrvRmssd: Double?
    public var hrvSdnn: Double?
    public var hrvBeats: Int?
    public var pttMeanMs: Double?
    public var pttSdMs: Double?
    public var prMs: Double?
    public var qrsMs: Double?
    public var qtMs: Double?
    public var qtcMs: Double?
    public var pWaveScore: Double?
    public var rhythmClass: String?
    public var rhythmConfidence: Double?
    public var rhythmAlertedAt: Int?
    public var rhythmModelVersion: String?
    public var analysisVersion: Int

    public init(deviceId: String, startTs: Int, endTs: Int, recordCount: Int, sampleCount: Int,
                sampleRateHz: Double?, rateConfidence: Double, rateStatus: String, quality: Double,
                usableSeconds: Double, beatCount: Int?, meanHr: Double?, analysisVersion: Int) {
        self.deviceId = deviceId
        self.startTs = startTs
        self.endTs = endTs
        self.recordCount = recordCount
        self.sampleCount = sampleCount
        self.sampleRateHz = sampleRateHz
        self.rateConfidence = rateConfidence
        self.rateStatus = rateStatus
        self.quality = quality
        self.usableSeconds = usableSeconds
        self.beatCount = beatCount
        self.meanHr = meanHr
        self.analysisVersion = analysisVersion
    }

    /// True when both rows describe the same samples read the same way, so results computed from one
    /// still apply to the other.
    /// Kotlin twin: `EcgCaptureEntity.sameBasis`.
    public func sameBasis(as other: EcgCaptureRow) -> Bool {
        startTs == other.startTs && endTs == other.endTs && recordCount == other.recordCount
            && sampleCount == other.sampleCount && sampleRateHz == other.sampleRateHz
            && analysisVersion == other.analysisVersion
    }

    /// `fresh` carrying over what later analyses wrote on `old`. Results are dropped when the basis
    /// changed, except `rhythmAlertedAt`: an alert already shown must not be shown again. A pulse or
    /// morphology value `fresh` already holds wins over the old one.
    /// Kotlin twin: `EcgCaptureEntity.merged`.
    public static func merged(fresh: EcgCaptureRow, old: EcgCaptureRow) -> EcgCaptureRow {
        var row = fresh
        row.rhythmAlertedAt = old.rhythmAlertedAt
        guard fresh.sameBasis(as: old) else { return row }
        row.hrvRmssd = old.hrvRmssd
        row.hrvSdnn = old.hrvSdnn
        row.hrvBeats = old.hrvBeats
        row.pttMeanMs = fresh.pttMeanMs ?? old.pttMeanMs
        row.pttSdMs = fresh.pttSdMs ?? old.pttSdMs
        row.prMs = fresh.prMs ?? old.prMs
        row.qrsMs = fresh.qrsMs ?? old.qrsMs
        row.qtMs = fresh.qtMs ?? old.qtMs
        row.qtcMs = fresh.qtcMs ?? old.qtcMs
        row.pWaveScore = fresh.pWaveScore ?? old.pWaveScore
        row.rhythmClass = old.rhythmClass
        row.rhythmConfidence = old.rhythmConfidence
        row.rhythmModelVersion = old.rhythmModelVersion
        return row
    }

    /// The row to write for `fresh` over the stored rows it replaces (newest first), or nil when that would
    /// change nothing. The row with the same start wins, else the one with most records.
    /// Kotlin twin: `EcgCaptureEntity.derived`.
    static func derived(fresh: EcgCaptureRow, replaced: [EcgCaptureRow]) -> EcgCaptureRow? {
        guard let old = replaced.first(where: { $0.startTs == fresh.startTs })
            ?? replaced.max(by: { $0.recordCount < $1.recordCount }) else { return fresh }
        var row = merged(fresh: fresh, old: old)
        row.rhythmAlertedAt = replaced.compactMap(\.rhythmAlertedAt).max()
        return row == old && replaced.count == 1 ? nil : row
    }
}

extension WhoopStore {
    /// Captures of one device, newest first.
    /// Kotlin twin: `WhoopRepository.ecgCaptures`.
    public func ecgCaptures(deviceId: String, limit: Int = 500) async throws -> [EcgCaptureRow] {
        try syncRead { db in
            try EcgCaptureRow.fetchAll(db, sql: """
                SELECT * FROM ecgCapture WHERE deviceId = ? ORDER BY startTs DESC LIMIT ?
                """, arguments: [deviceId, limit])
        }
    }

    /// Write a freshly derived capture over the rows it supersedes. Reading, merging and writing share one
    /// transaction, so results another writer stored in between are not lost. False when nothing changed.
    /// Kotlin twin: `WhoopRepository.saveDerivedEcgCapture`.
    @discardableResult
    public func saveDerivedEcgCapture(_ fresh: EcgCaptureRow, replacingStartTs: [Int]) async throws -> Bool {
        try syncWrite { db in
            var starts = replacingStartTs
            starts.append(fresh.startTs)
            var seen = Set<Int>()
            var replaced = [EcgCaptureRow]()
            for start in starts where seen.insert(start).inserted {
                if let row = try EcgCaptureRow.fetchOne(db, sql: """
                    SELECT * FROM ecgCapture WHERE deviceId = ? AND startTs = ?
                    """, arguments: [fresh.deviceId, start]) {
                    replaced.append(row)
                }
            }
            guard let row = EcgCaptureRow.derived(fresh: fresh, replaced: replaced) else { return false }
            for old in replaced where old.startTs != row.startTs {
                try db.execute(sql: "DELETE FROM ecgCapture WHERE deviceId = ? AND startTs = ?",
                               arguments: [row.deviceId, old.startTs])
            }
            try row.insert(db, onConflict: .replace)
            return true
        }
    }

    /// Store the ECG HRV result on one capture. Writes nothing, and returns false, when the row is gone or
    /// no longer holds the `recordCount` records the result was computed from. Repeating it is harmless.
    /// Kotlin twin: `WhoopRepository.saveEcgHrv`.
    @discardableResult
    public func saveEcgHrv(deviceId: String, startTs: Int, recordCount: Int, rmssd: Double, sdnn: Double,
                           beats: Int) async throws -> Bool {
        try syncWrite { db in
            try db.execute(sql: """
                UPDATE ecgCapture SET hrvRmssd = ?, hrvSdnn = ?, hrvBeats = ?
                WHERE deviceId = ? AND startTs = ? AND recordCount = ?
                """, arguments: [rmssd, sdnn, beats, deviceId, startTs, recordCount])
            return db.changesCount > 0
        }
    }

    /// Store the pulse-arrival and morphology columns of `row`, only while the stored capture still has the
    /// same basis. False when it changed, is gone, or already holds these values.
    /// Kotlin twin: `WhoopRepository.saveEcgBeatMetrics`.
    @discardableResult
    public func saveEcgBeatMetrics(_ row: EcgCaptureRow) async throws -> Bool {
        try syncWrite { db in
            guard var stored = try EcgCaptureRow.fetchOne(db, sql: """
                SELECT * FROM ecgCapture WHERE deviceId = ? AND startTs = ?
                """, arguments: [row.deviceId, row.startTs]), stored.sameBasis(as: row) else { return false }
            let before = stored
            stored.pttMeanMs = row.pttMeanMs
            stored.pttSdMs = row.pttSdMs
            stored.prMs = row.prMs
            stored.qrsMs = row.qrsMs
            stored.qtMs = row.qtMs
            stored.qtcMs = row.qtcMs
            stored.pWaveScore = row.pWaveScore
            if stored == before { return false }
            try stored.update(db)
            return true
        }
    }

    /// The record second of every banked ECG record, ascending. Reads no waveform bytes.
    /// Kotlin twin: `WhoopRepository.ecgRecordTimestamps`.
    public func ecgRecordTimestamps(deviceId: String) async throws -> [Int] {
        try syncRead { db in
            try Int.fetchAll(db, sql: "SELECT ts FROM ecgWaveformSample WHERE deviceId = ? ORDER BY ts",
                             arguments: [deviceId])
        }
    }

    /// The stored records of one capture, in order; at most `limit` of them when it is not negative.
    /// Kotlin twin: `WhoopRepository.ecgWaveformRecords`.
    public func ecgWaveformRecords(deviceId: String, from: Int, to: Int,
                                   limit: Int = -1) async throws -> [EcgWaveformSample] {
        try syncRead { db in
            try Row.fetchAll(db, sql: """
                SELECT ts, sequence, record FROM ecgWaveformSample
                WHERE deviceId = ? AND ts >= ? AND ts <= ? ORDER BY ts, sequence LIMIT ?
                """, arguments: [deviceId, from, to, limit])
                .map { row in
                    let blob: Data = row["record"]
                    return EcgWaveformSample(ts: row["ts"], sequence: row["sequence"], record: [UInt8](blob))
                }
        }
    }

    /// R-R intervals the strap reported live or banked beside a capture, for the calibration cross-check.
    /// One channel, never both: the first of the standard 0x2A37 profile and the WHOOP 5 history channel
    /// with at least 8 plausible intervals, else the one with the most (the standard profile on a tie).
    /// Kotlin twin: `WhoopRepository.ecgReferenceRr`.
    public func ecgReferenceRr(deviceId: String, from: Int, to: Int) async throws -> [Double] {
        try syncRead { db in
            var best = [Int]()
            var bestCount = -1
            for channel in [RRSourceChannel.whoop5Standard, RRSourceChannel.whoop5Historical] {
                let rr = try Int.fetchAll(db, sql: """
                    SELECT rrMs FROM rrInterval
                    WHERE deviceId = ? AND ts >= ? AND ts <= ? AND srcChannel = ?
                      AND (tsSuspect IS NULL OR tsSuspect <> 1)
                    ORDER BY ts
                    """, arguments: [deviceId, from, to, channel.rawValue])
                let plausible = rr.filter { $0 >= 270 && $0 <= 2000 }.count
                if plausible > bestCount {
                    best = rr
                    bestCount = plausible
                }
                if plausible >= 8 { break }
            }
            return best.map { Double($0) }
        }
    }
}
