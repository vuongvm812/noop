import XCTest
import GRDB
import WhoopProtocol
@testable import WhoopStore

final class EcgCaptureStoreTests: XCTestCase {
    private let device = "my-whoop"
    private let base = 1_700_000_000

    private func store(standard: [Int], historical: [Int]) async throws -> WhoopStore {
        let store = try await WhoopStore.inMemory()
        try await store.upsertDevice(id: device, mac: nil, name: nil)
        let rows = standard.enumerated().map {
            RRInterval(ts: base + $0.offset, rrMs: $0.element, srcChannel: .whoop5Standard)
        } + historical.enumerated().map {
            RRInterval(ts: base + $0.offset, rrMs: $0.element, srcChannel: .whoop5Historical)
        }
        _ = try await store.insert(Streams(rr: rows), deviceId: device)
        return store
    }

    private func reference(standard: [Int], historical: [Int]) async throws -> [Double] {
        let store = try await store(standard: standard, historical: historical)
        return try await store.ecgReferenceRr(deviceId: device, from: base, to: base + 100)
    }

    func testReferenceRrChannelChoice() async throws {
        let eight = [Int](repeating: 900, count: 8)
        let nine = [Int](repeating: 910, count: 9)
        // The standard profile wins once it has enough, even when history has more.
        var rr = try await reference(standard: eight, historical: nine)
        XCTAssertEqual(rr, eight.map(Double.init))
        // Too few on the standard profile: history with enough is used.
        rr = try await reference(standard: [900, 900], historical: nine)
        XCTAssertEqual(rr, nine.map(Double.init))
        // Neither has enough: the one with more plausible intervals, all of its rows.
        rr = try await reference(standard: [900, 100, 100, 100], historical: [910, 910, 3000])
        XCTAssertEqual(rr, [910, 910, 3000])
        // A tie goes to the standard profile.
        rr = try await reference(standard: [900, 100], historical: [910])
        XCTAssertEqual(rr, [900, 100])
    }

    func testReferenceRrExcludesSuspectTimestamps() async throws {
        let store = try await store(standard: [Int](repeating: 900, count: 10), historical: [])
        try await store.markFutureRrSuspectForTest(nowSeconds: base - 86_400)
        let rr = try await store.ecgReferenceRr(deviceId: device, from: base, to: base + 100)
        XCTAssertEqual(rr, [])
    }

    private func row(startTs: Int, recordCount: Int) -> EcgCaptureRow {
        EcgCaptureRow(deviceId: device, startTs: startTs, endTs: startTs + recordCount - 1,
                      recordCount: recordCount, sampleCount: recordCount * 500, sampleRateHz: 500,
                      rateConfidence: 1, rateStatus: "calibrated", quality: 1,
                      usableSeconds: Double(recordCount), beatCount: 10, meanHr: 60, analysisVersion: 1)
    }

    func testSaveDerivedMergesSupersededRowsAndSkipsAnUnchangedOne() async throws {
        let store = try await WhoopStore.inMemory()
        var early = row(startTs: base, recordCount: 5)
        early.rhythmAlertedAt = 20
        var late = row(startTs: base + 5, recordCount: 10)
        late.rhythmAlertedAt = 10
        try await store.putCapture(early)
        try await store.putCapture(late)

        let fresh = row(startTs: base, recordCount: 15)
        var wrote = try await store.saveDerivedEcgCapture(fresh, replacingStartTs: [base + 5, base])
        XCTAssertTrue(wrote)
        var rows = try await store.ecgCaptures(deviceId: device)
        XCTAssertEqual(rows.map(\.recordCount), [15])
        XCTAssertEqual(rows.first?.rhythmAlertedAt, 20)

        var analysed = rows[0]
        analysed.hrvRmssd = 42
        try await store.putCapture(analysed)
        // The row at the fresh start is read even when the caller does not name it.
        wrote = try await store.saveDerivedEcgCapture(fresh, replacingStartTs: [])
        XCTAssertFalse(wrote)
        rows = try await store.ecgCaptures(deviceId: device)
        XCTAssertEqual(rows, [analysed])
    }

    func testHrvWriteIsIdempotentAndNeedsTheSameBasis() async throws {
        let store = try await WhoopStore.inMemory()
        try await store.putCapture(row(startTs: 10, recordCount: 60))
        let first = try await store.saveEcgHrv(deviceId: "my-whoop", startTs: 10, recordCount: 60,
                                               rmssd: 31.5, sdnn: 40, beats: 58)
        let once = try await store.ecgCaptures(deviceId: "my-whoop")
        let again = try await store.saveEcgHrv(deviceId: "my-whoop", startTs: 10, recordCount: 60,
                                               rmssd: 31.5, sdnn: 40, beats: 58)
        let twice = try await store.ecgCaptures(deviceId: "my-whoop")
        XCTAssertTrue(first)
        XCTAssertTrue(again)
        XCTAssertEqual(once, twice)
        XCTAssertEqual(twice.map(\.hrvRmssd), [31.5])
        XCTAssertEqual(twice.map(\.hrvSdnn), [40])
        XCTAssertEqual(twice.map(\.hrvBeats), [58])

        // The row grew since the result was computed, or is gone: nothing is written.
        let stale = try await store.saveEcgHrv(deviceId: "my-whoop", startTs: 10, recordCount: 59,
                                               rmssd: 1, sdnn: 1, beats: 1)
        let missing = try await store.saveEcgHrv(deviceId: "my-whoop", startTs: 11, recordCount: 60,
                                                 rmssd: 1, sdnn: 1, beats: 1)
        let after = try await store.ecgCaptures(deviceId: "my-whoop")
        XCTAssertFalse(stale)
        XCTAssertFalse(missing)
        XCTAssertEqual(after, twice)
    }

    func testDeletingADevicesDataRemovesItsCaptures() throws {
        let dbq = try DatabaseQueue()
        try WhoopStore.makeMigrator().migrate(dbq)
        try dbq.write { db in
            try row(startTs: base, recordCount: 5).insert(db)
            var other = row(startTs: base, recordCount: 5)
            other.deviceId = "other"
            try other.insert(db)
        }
        try DeviceRegistryStore(dbQueue: dbq).deleteAllData(deviceId: device)
        let left = try dbq.read { try String.fetchAll($0, sql: "SELECT deviceId FROM ecgCapture") }
        XCTAssertEqual(left, ["other"])
    }
}

private extension WhoopStore {
    /// Stands in for a later analysis writing its columns onto a stored row.
    func putCapture(_ row: EcgCaptureRow) async throws {
        try syncWrite { db in try row.insert(db, onConflict: .replace) }
    }

    /// One write carries a derived row's pulse and morphology; what it could not compute is kept.
    func testMergeLetsFreshPulseAndMorphologyWinAndKeepsTheRest() {
        var old = EcgCaptureRow(deviceId: "d", startTs: 10, endTs: 19, recordCount: 10, sampleCount: 5_000,
                                sampleRateHz: 500, rateConfidence: 1, rateStatus: "calibrated", quality: 1,
                                usableSeconds: 10, beatCount: 11, meanHr: 66, analysisVersion: 3)
        var fresh = old
        old.pttMeanMs = 200
        old.pttSdMs = 5
        old.prMs = 160
        old.hrvRmssd = 30
        fresh.prMs = 170
        fresh.qrsMs = 90
        let row = EcgCaptureRow.merged(fresh: fresh, old: old)
        XCTAssertEqual([row.pttMeanMs, row.pttSdMs, row.prMs, row.qrsMs, row.qtMs, row.hrvRmssd],
                       [200, 5, 170, 90, nil, 30])
        fresh.analysisVersion = 4
        let dropped = EcgCaptureRow.merged(fresh: fresh, old: old)
        XCTAssertEqual([dropped.pttMeanMs, dropped.prMs, dropped.hrvRmssd], [nil, 170, nil])
    }
}
