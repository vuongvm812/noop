import XCTest
import WhoopProtocol
@testable import WhoopStore

final class InsertAdvancingCursorTests: XCTestCase {
    func testRowsAndCursorLandTogether() async throws {
        let store = try await WhoopStore.inMemory()
        var streams = Streams()
        streams.hr = [HRSample(ts: 1_750_000_000, bpm: 60)]
        let counts = try await store.insert(streams, deviceId: "d", advancingCursor: "strap_trim", to: 42)
        XCTAssertEqual(counts.hr, 1)
        let cursor = try await store.cursor("strap_trim")
        XCTAssertEqual(cursor, 42)
        // A re-insert adds no rows and still moves the cursor.
        let again = try await store.insert(streams, deviceId: "d", advancingCursor: "strap_trim", to: 43)
        XCTAssertEqual(again.hr, 0)
        let moved = try await store.cursor("strap_trim")
        XCTAssertEqual(moved, 43)
    }

    func testAnEmptyBatchStillWritesTheCursor() async throws {
        let store = try await WhoopStore.inMemory()
        try await store.insert(Streams(), deviceId: "d", advancingCursor: "strap_trim", to: 7)
        let cursor = try await store.cursor("strap_trim")
        XCTAssertEqual(cursor, 7)
    }
}
