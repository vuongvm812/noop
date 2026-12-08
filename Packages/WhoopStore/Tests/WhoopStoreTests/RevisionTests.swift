import XCTest
import WhoopProtocol
@testable import WhoopStore

final class RevisionTests: XCTestCase {
    private func fileStore() async throws -> (WhoopStore, String) {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("revision-\(UUID().uuidString).sqlite").path
        return (try await WhoopStore(path: path), path)
    }

    func testTheChangeTokenMovesOnAWriteFromAnyHandle() async throws {
        let (store, path) = try await fileStore()
        defer { try? FileManager.default.removeItem(atPath: path) }
        let first = try await store.changeToken()
        let again = try await store.changeToken()
        XCTAssertEqual(first, again)

        _ = try await store.upsertMetricSeries([MetricPoint(day: "2026-01-01", key: "k", value: 1)], deviceId: "d")
        let own = try await store.changeToken()
        XCTAssertNotEqual(own, first, "a write through this store")

        let other = try await WhoopStore(path: path)
        try await other.insert(Streams(hr: [HRSample(ts: 100, bpm: 60)]), deviceId: "d")
        let foreign = try await store.changeToken()
        XCTAssertNotEqual(foreign, own, "a write through a second handle")
    }

    func testTheViewFingerprintIgnoresAnIdenticalRewriteAndSeesARealChange() async throws {
        let store = try await WhoopStore.inMemory()
        let point = MetricPoint(day: "2026-01-01", key: "k", value: 1)
        _ = try await store.upsertMetricSeries([point], deviceId: "d")
        let first = try await store.viewDataFingerprint()

        _ = try await store.upsertMetricSeries([point], deviceId: "d")
        let rewritten = try await store.viewDataFingerprint()
        XCTAssertEqual(rewritten, first)

        _ = try await store.upsertMetricSeries([MetricPoint(day: "2026-01-01", key: "k", value: 2)], deviceId: "d")
        let changed = try await store.viewDataFingerprint()
        XCTAssertNotEqual(changed, first)

        try await store.insert(Streams(hr: [HRSample(ts: 100, bpm: 60)]), deviceId: "d")
        let raw = try await store.viewDataFingerprint()
        XCTAssertNotEqual(raw, changed)
    }
}
