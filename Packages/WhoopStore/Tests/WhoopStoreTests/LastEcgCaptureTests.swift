import XCTest
import WhoopProtocol
@testable import WhoopStore

final class LastEcgCaptureTests: XCTestCase {

    private func insert(_ store: WhoopStore, ts: [Int], deviceId: String = "my-whoop") async throws {
        let record = [UInt8](repeating: 0, count: Whoop5Ecg.r16InnerLength)
        let samples = ts.enumerated().map { EcgWaveformSample(ts: $0.element, sequence: $0.offset, record: record) }
        _ = try await store.insert(Streams(ecgWaveform: samples), deviceId: deviceId)
    }

    func testEmptyTableReadsNil() async throws {
        let store = try await WhoopStore.inMemory()
        let capture = try await store.lastEcgCapture(deviceId: "my-whoop")
        XCTAssertNil(capture)
    }

    func testReturnsOnlyTheNewestReading() async throws {
        let store = try await WhoopStore.inMemory()
        // An older reading, then a newer one with two records in its opening second and a short drop-out.
        try await insert(store, ts: [100, 101, 102, 500, 500, 501, 511])
        let capture = try await store.lastEcgCapture(deviceId: "my-whoop")
        XCTAssertEqual(capture, EcgCaptureSummary(startTs: 500, endTs: 511, recordCount: 4))
    }

    func testGapBeyondTheLimitSplitsReadings() async throws {
        let store = try await WhoopStore.inMemory()
        try await insert(store, ts: [500, 511])
        let capture = try await store.lastEcgCapture(deviceId: "my-whoop")
        XCTAssertEqual(capture, EcgCaptureSummary(startTs: 511, endTs: 511, recordCount: 1))
    }

    func testReadIsScopedToTheDevice() async throws {
        let store = try await WhoopStore.inMemory()
        try await insert(store, ts: [100], deviceId: "other")
        let capture = try await store.lastEcgCapture(deviceId: "my-whoop")
        XCTAssertNil(capture)
    }
}
