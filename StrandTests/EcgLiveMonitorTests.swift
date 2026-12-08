import XCTest
import WhoopProtocol
@testable import Strand

@MainActor
final class EcgLiveMonitorTests: XCTestCase {
    /// A minimal live R17 inner record: the 26 fixed bytes with no samples.
    private func packet(_ sequence: UInt32) throws -> LabradorR17 {
        var inner = [UInt8](repeating: 0, count: 26)
        inner[0] = 43
        inner[1] = 17
        for i in 0..<4 {
            inner[3 + i] = UInt8(truncatingIfNeeded: sequence >> (8 * i))
            inner[7 + i] = UInt8(truncatingIfNeeded: (1_700_000_000 + sequence) >> (8 * i))
        }
        return try XCTUnwrap(Whoop5Ecg.parseR17(inner: inner))
    }

    func testBufferIsBounded() throws {
        let monitor = EcgLiveMonitor()
        monitor.start()
        defer { monitor.stop() }
        for i in 0..<(EcgLiveMonitor.maxRecords + 5) {
            monitor.ingest(try packet(UInt32(i)))
        }
        XCTAssertEqual(EcgLiveMonitor.maxRecords, 120)
        XCTAssertEqual(monitor.recordCount, 120)
    }

    func testResentFrameCountsOnce() throws {
        let monitor = EcgLiveMonitor()
        monitor.start()
        defer { monitor.stop() }
        monitor.ingest(try packet(1))
        monitor.ingest(try packet(1))
        XCTAssertEqual(monitor.recordCount, 1)
        monitor.ingest(try packet(2))
        XCTAssertEqual(monitor.recordCount, 2)
    }
}
