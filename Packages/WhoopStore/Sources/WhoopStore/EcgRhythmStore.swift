import Foundation
import GRDB

// The writers of the `ecgCapture` rhythm columns. Kotlin twin: `EcgRhythmStore`. See docs/ECG_CAPTURES.md.

extension WhoopStore {
    /// Store the rhythm result computed from `basis`. Nothing is written when the stored row has since
    /// changed basis, or already carries this result. True when the row changed.
    /// Kotlin twin: `WhoopRepository.saveEcgRhythm`.
    @discardableResult
    public func saveEcgRhythm(basis: EcgCaptureRow, rhythmClass: String, confidence: Double,
                              modelVersion: String) async throws -> Bool {
        try syncWrite { db in
            guard let stored = try EcgCaptureRow.fetchOne(db, sql: """
                SELECT * FROM ecgCapture WHERE deviceId = ? AND startTs = ?
                """, arguments: [basis.deviceId, basis.startTs]), stored.sameBasis(as: basis) else { return false }
            var row = stored
            row.rhythmClass = rhythmClass
            row.rhythmConfidence = confidence
            row.rhythmModelVersion = modelVersion
            if row == stored { return false }
            try row.insert(db, onConflict: .replace)
            return true
        }
    }

    /// Take the one alert a capture may raise. True for exactly one caller, ever.
    public func claimEcgRhythmAlert(deviceId: String, startTs: Int, at: Int) async throws -> Bool {
        try syncWrite { db in
            try db.execute(sql: """
                UPDATE ecgCapture SET rhythmAlertedAt = ?
                WHERE deviceId = ? AND startTs = ? AND rhythmAlertedAt IS NULL
                """, arguments: [at, deviceId, startTs])
            return db.changesCount == 1
        }
    }

    /// Give back an alert claimed at `at` whose notification could not be posted. A claim made at any
    /// other time is left alone.
    public func releaseEcgRhythmAlert(deviceId: String, startTs: Int, at: Int) async throws {
        try syncWrite { db in
            try db.execute(sql: """
                UPDATE ecgCapture SET rhythmAlertedAt = NULL
                WHERE deviceId = ? AND startTs = ? AND rhythmAlertedAt = ?
                """, arguments: [deviceId, startTs, at])
        }
    }
}
