import XCTest
import GRDB
import WhoopProtocol
@testable import WhoopStore
@testable import StrandAnalytics

final class EcgCaptureAnalyzerTests: XCTestCase {
    private let device = "my-whoop"
    private let base = 1_760_000_000

    /// A stored R16 inner record carrying `samples` at record index `index`, one record per second.
    private func inner(index: Int, samples: [Int32], averageHR: UInt8) -> [UInt8] {
        var b = [UInt8](repeating: 0, count: Whoop5Ecg.r16InnerLength)
        b[0] = 47
        b[1] = 16
        func put(_ value: UInt32, at: Int, bytes: Int) {
            for i in 0..<bytes { b[at + i] = UInt8((value >> (8 * UInt32(i))) & 0xFF) }
        }
        put(UInt32(1000 + index), at: 3, bytes: 4)
        put(UInt32(base + index), at: 7, bytes: 4)
        b[13] = 3
        b[14] = 0x08
        b[19] = averageHR
        put(UInt32(samples.count), at: 24, bytes: 2)
        for (i, s) in samples.enumerated() {
            let raw = Int(s) & 0x3FFFF
            let o = 26 + i * 3
            b[o] = UInt8(raw >> 16)
            b[o + 1] = UInt8((raw >> 8) & 0xFF)
            b[o + 2] = UInt8(raw & 0xFF)
        }
        return b
    }

    private func bank(_ store: WhoopStore, records: Range<Int>, averageHR: UInt8 = 66) async throws {
        let signal = EcgTestSignals.ecg(bpm: 66, rate: 500, seconds: 30).samples
        let rows = records.map { i in
            EcgWaveformSample(ts: base + i, sequence: 1000 + i,
                              record: inner(index: i, samples: Array(signal[(i * 500)..<((i + 1) * 500)]),
                                            averageHR: averageHR))
        }
        _ = try await store.insert(Streams(ecgWaveform: rows), deviceId: device)
    }

    func testRefreshIsIdempotentAndGrowsWithLaterRecords() async throws {
        let store = try await WhoopStore.inMemory()
        try await bank(store, records: 0..<10)
        let first = try await EcgCaptureAnalyzer.refresh(store: store, deviceId: device, now: base + 100)
        XCTAssertEqual(first, 1)
        let before = try await store.ecgCaptures(deviceId: device)
        XCTAssertEqual(before.first?.recordCount, 10)
        XCTAssertEqual(before.first?.sampleRateHz ?? 0, 500, accuracy: 1)
        let again = try await EcgCaptureAnalyzer.refresh(store: store, deviceId: device, now: base + 100)
        XCTAssertEqual(again, 0)

        try await bank(store, records: 10..<30)
        let grown = try await EcgCaptureAnalyzer.refresh(store: store, deviceId: device, now: base + 100)
        XCTAssertEqual(grown, 1)
        let after = try await store.ecgCaptures(deviceId: device)
        XCTAssertEqual(after.count, 1)
        XCTAssertEqual(after.first?.recordCount, 30)
        XCTAssertEqual(after.first?.sampleCount, 15_000)
        XCTAssertEqual(after.first?.meanHr ?? 0, 66, accuracy: 2)
    }

    func testLaterResultsSurviveAnUnchangedBasisAndAreDroppedWhenItChanges() async throws {
        let store = try await WhoopStore.inMemory()
        try await bank(store, records: 0..<20)
        try await EcgCaptureAnalyzer.refresh(store: store, deviceId: device, now: base + 100)
        var row = try await store.ecgCaptures(deviceId: device)[0]
        row.hrvRmssd = 42
        row.rhythmAlertedAt = 123
        try await store.putCapture(row)
        try await EcgCaptureAnalyzer.refresh(store: store, deviceId: device, now: base + 100)
        var read = try await store.ecgCaptures(deviceId: device)[0]
        XCTAssertEqual(read.hrvRmssd, 42)

        // Still short of the usable seconds a reading needs, so nothing replaces the dropped result.
        try await bank(store, records: 20..<29)
        try await EcgCaptureAnalyzer.refresh(store: store, deviceId: device, now: base + 100)
        read = try await store.ecgCaptures(deviceId: device)[0]
        XCTAssertNil(read.hrvRmssd)
        XCTAssertEqual(read.rhythmAlertedAt, 123)
    }

    func testRefreshWritesTheHrvColumnsOfAReadableCapture() async throws {
        let store = try await WhoopStore.inMemory()
        try await bank(store, records: 0..<30)
        try await EcgCaptureAnalyzer.refresh(store: store, deviceId: device, now: base + 100)
        let row = try await store.ecgCaptures(deviceId: device)[0]
        let loaded = try await EcgCaptureAnalyzer.load(store: store, capture: row)
        guard case .reading(let hrv) = EcgHrv.compute(try XCTUnwrap(loaded)) else { return XCTFail("refused") }
        XCTAssertEqual(row.hrvRmssd, hrv.rmssd)
        XCTAssertEqual(row.hrvSdnn, hrv.sdnn)
        XCTAssertEqual(row.hrvBeats, hrv.beats)
    }

    func testARowFromAnOlderAnalysisVersionGetsHrvOnTheNextRefresh() async throws {
        let store = try await WhoopStore.inMemory()
        try await bank(store, records: 0..<30)
        try await EcgCaptureAnalyzer.refresh(store: store, deviceId: device, now: base + 100)
        let current = try await store.ecgCaptures(deviceId: device)[0]
        var old = current
        old.analysisVersion = 1
        old.hrvRmssd = nil
        old.hrvSdnn = nil
        old.hrvBeats = nil
        old.rhythmAlertedAt = 123
        try await store.putCapture(old)

        let written = try await EcgCaptureAnalyzer.refresh(store: store, deviceId: device, now: base + 100)
        XCTAssertEqual(written, 1)
        let row = try await store.ecgCaptures(deviceId: device)[0]
        XCTAssertNotNil(row.hrvRmssd)
        var expected = current
        expected.rhythmAlertedAt = 123
        XCTAssertEqual(row, expected)
    }

    func testUncalibratedCaptureStoresNoBeats() async throws {
        let store = try await WhoopStore.inMemory()
        try await bank(store, records: 0..<10, averageHR: 0)
        try await EcgCaptureAnalyzer.refresh(store: store, deviceId: device, now: base + 100)
        let row = try await store.ecgCaptures(deviceId: device)[0]
        XCTAssertNil(row.sampleRateHz)
        XCTAssertNil(row.beatCount)
        XCTAssertNil(row.meanHr)
        XCTAssertEqual(row.rateStatus, EcgRateStatus.noReference.rawValue)
        let again = try await EcgCaptureAnalyzer.refresh(store: store, deviceId: device, now: base + 100)
        XCTAssertEqual(again, 0)
    }

    private func insertReferenceRr(_ store: WhoopStore, seconds: Range<Int>) async throws {
        let rr = seconds.map { RRInterval(ts: base + $0, rrMs: 909, srcChannel: .whoop5Standard) }
        _ = try await store.insert(Streams(rr: rr), deviceId: device)
    }

    func testLateReferenceRrCalibratesWithinTheRetryWindow() async throws {
        let store = try await WhoopStore.inMemory()
        try await bank(store, records: 0..<10, averageHR: 0)
        try await EcgCaptureAnalyzer.refresh(store: store, deviceId: device, now: base + 100)
        try await insertReferenceRr(store, seconds: 0..<10)
        let written = try await EcgCaptureAnalyzer.refresh(store: store, deviceId: device,
                                                           now: base + 9 + EcgCaptureAnalyzer.retrySeconds)
        XCTAssertEqual(written, 1)
        let row = try await store.ecgCaptures(deviceId: device)[0]
        XCTAssertEqual(row.rateStatus, EcgRateStatus.calibrated.rawValue)
    }

    func testReferenceRrAfterTheRetryWindowIsIgnored() async throws {
        let store = try await WhoopStore.inMemory()
        try await bank(store, records: 0..<10, averageHR: 0)
        try await EcgCaptureAnalyzer.refresh(store: store, deviceId: device, now: base + 100)
        try await insertReferenceRr(store, seconds: 0..<10)
        let written = try await EcgCaptureAnalyzer.refresh(store: store, deviceId: device,
                                                           now: base + 10 + EcgCaptureAnalyzer.retrySeconds)
        XCTAssertEqual(written, 0)
        let row = try await store.ecgCaptures(deviceId: device)[0]
        XCTAssertEqual(row.rateStatus, EcgRateStatus.noReference.rawValue)
    }

    func testLoadUsesTheStoredCalibration() async throws {
        let store = try await WhoopStore.inMemory()
        try await bank(store, records: 0..<10, averageHR: 0)
        try await EcgCaptureAnalyzer.refresh(store: store, deviceId: device, now: base + 100)
        let row = try await store.ecgCaptures(deviceId: device)[0]
        // R-R that arrives afterwards would calibrate a fresh pass, but the row still says otherwise.
        try await insertReferenceRr(store, seconds: 0..<10)
        let loaded = try await EcgCaptureAnalyzer.load(store: store, capture: row)
        XCTAssertEqual(loaded?.calibration.status, .noReference)
        XCTAssertNil(loaded?.calibration.rateHz)
        XCTAssertEqual(loaded?.peaks, [])
        XCTAssertEqual(loaded?.usableSeconds, row.usableSeconds)
    }

    func testOnlyTheFirstRecordsOfALongCaptureAreAnalysed() async throws {
        let store = try await WhoopStore.inMemory()
        let count = EcgCaptureAnalyzer.maxRecords + 10
        let rows = (0..<count).map { i in
            EcgWaveformSample(ts: base + i, sequence: 1000 + i,
                              record: inner(index: i, samples: [Int32](repeating: 0, count: 10), averageHR: 0))
        }
        _ = try await store.insert(Streams(ecgWaveform: rows), deviceId: device)
        try await EcgCaptureAnalyzer.refresh(store: store, deviceId: device, now: base + 10_000)
        let row = try await store.ecgCaptures(deviceId: device)[0]
        XCTAssertEqual(row.recordCount, count)
        XCTAssertEqual(row.sampleCount, EcgCaptureAnalyzer.maxRecords * 10)
        let loaded = try await EcgCaptureAnalyzer.load(store: store, capture: row)
        XCTAssertEqual(loaded?.spans.count, EcgCaptureAnalyzer.maxRecords)
    }

    func testConcurrentRefreshesWriteOnce() async throws {
        let store = try await WhoopStore.inMemory()
        try await bank(store, records: 0..<10)
        let device = self.device
        let now = base + 100
        async let a = EcgCaptureAnalyzer.refresh(store: store, deviceId: device, now: now)
        async let b = EcgCaptureAnalyzer.refresh(store: store, deviceId: device, now: now)
        let written = try await a + b
        XCTAssertEqual(written, 1)
    }

    func testUnsteadyRecordClockIsRefusedAsIrregularTiming() {
        let signal = EcgTestSignals.ecg(bpm: 66, rate: 500, seconds: 10).samples
        // Record steps alternate between 0.1 s and 4 s: one run, but no steady rate.
        var time = 1_000_000.0
        let records = EcgTestSignals.records(signal, rate: 500, perRecord: 500, averageHR: 66).enumerated()
            .map { i, r -> EcgRecord in
                if i > 0 { time += i % 4 < 2 ? 0.1 : 4.0 }
                let whole = UInt32(time)
                return EcgRecord(kind: r.kind, sequence: r.sequence, strapSeconds: whole,
                                 subseconds: UInt16((time - Double(whole)) * 32768), samples: r.samples,
                                 sampleFlags: r.sampleFlags, qualityRaw: r.qualityRaw, contact: r.contact,
                                 unreadableRaw: r.unreadableRaw, averageHR: r.averageHR, liveHR: r.liveHR)
            }
        let analysis = EcgCaptureAnalysis.analyze(records: records, referenceRrMs: [])
        XCTAssertEqual(analysis.calibration.status, .irregularTiming)
        XCTAssertNil(analysis.calibration.timingRateHz)
        XCTAssertEqual(analysis.usableSeconds, 0)
    }

    func testSignalWithoutBeatsIsRefusedAsTooFewBeats() {
        let records = EcgTestSignals.records([Int32](repeating: 0, count: 5_000), rate: 500, perRecord: 500,
                                             averageHR: 66)
        let analysis = EcgCaptureAnalysis.analyze(records: records, referenceRrMs: [])
        XCTAssertEqual(analysis.calibration.status, .tooFewBeats)
        XCTAssertNil(analysis.beatCount)
    }

    func testPrunedHeadKeepsTheStoredCapture() async throws {
        let store = try await WhoopStore.inMemory()
        try await bank(store, records: 0..<20)
        try await EcgCaptureAnalyzer.refresh(store: store, deviceId: device, now: base + 100)
        // Drop the head of the reading the way retention does.
        try await store.syncWrite { db in
            try db.execute(sql: "DELETE FROM ecgWaveformSample WHERE deviceId = ? AND ts < ?",
                           arguments: [device, base + 5])
        }
        let written = try await EcgCaptureAnalyzer.refresh(store: store, deviceId: device, now: base + 100)
        XCTAssertEqual(written, 0)
        let rows = try await store.ecgCaptures(deviceId: device)
        XCTAssertEqual(rows.map(\.recordCount), [20])
    }
}

private extension WhoopStore {
    /// Stands in for a later analysis writing its columns onto a stored row.
    func putCapture(_ row: EcgCaptureRow) async throws {
        try syncWrite { db in try row.insert(db, onConflict: .replace) }
    }
}
