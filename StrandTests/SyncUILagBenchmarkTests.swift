import XCTest
import Combine
@testable import Strand
import WhoopProtocol
import WhoopStore

/// What one offload chunk costs the UI: main-thread CPU spent before its ack goes out, and how often it
/// invalidates the observers of `LiveState`. Prints `BENCH …` figures; the only time-free fact asserted is
/// the invalidation count.
@MainActor
final class SyncUILagBenchmarkTests: XCTestCase {

    private static let v18Hex = "aa01740001003fb12f1280733d8401b69f266a66460066025a0265020000000000007b0a8d656463ff0012163cf6a439bf2924fd3ed763fe3e3200aa000000000000000000f7000901f10b0007010c020c00000000000000000000000000000000000000000000000100656f1e1e0000009d61a7c00000003e862817"

    private static func le32(_ v: UInt32) -> [UInt8] { (0..<4).map { UInt8((v >> (8 * $0)) & 0xFF) } }

    private static func record(unix: UInt32) -> [UInt8] {
        let c = Array(v18Hex)
        var f = stride(from: 0, to: c.count, by: 2).map { UInt8(String(c[$0...$0 + 1]), radix: 16)! }
        f.replaceSubrange(15..<19, with: le32(unix))
        f.replaceSubrange((f.count - 4)..<f.count, with: le32(crc32(f, 8, f.count - 4)))
        return f
    }

    private static func historyEnd(unix: UInt32, trim: UInt32) -> [UInt8] {
        puffinCommandFrame(cmd: 2, seq: 0, payload: le32(unix) + [0, 0] + le32(0) + le32(trim) + le32(16),
                           type: 49)
    }

    private static func console(_ text: String) -> [UInt8] {
        puffinCommandFrame(cmd: 0, seq: 0, payload: [UInt8](repeating: 0, count: 8) + Array(text.utf8),
                           type: 50)
    }

    private static func threadCPU() -> UInt64 { clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) }

    func testAckCostAndInvalidationsPerChunk() async throws {
        let store = try await WhoopStore.inMemory()
        let state = LiveState()
        let router = FrameRouter(state: state)
        router.family = .whoop5
        router.echoStrapConsole = { false }
        var endStartCPU: UInt64 = 0, endStartWall: UInt64 = 0
        var ackCPU: [UInt64] = [], ackWall: [UInt64] = []
        // Wired the way BLEManager wires it: the ack and each chunk's verdict bump the session counters.
        let backfiller = Backfiller(
            store: store, deviceId: "bench",
            ackTrim: { _, _ in
                ackCPU.append(Self.threadCPU() - endStartCPU)
                ackWall.append(DispatchTime.now().uptimeNanoseconds - endStartWall)
                state.syncChunksThisSession += 1
            },
            log: { state.append(log: $0) },
            onChunk: { decoded, console in
                if decoded { state.decodedChunksThisSession += 1 }
                if console { state.consoleChunksThisSession += 1 }
            })
        backfiller.begin(family: .whoop5)

        let chunks = 200, warmup = 10, records = 60, consoles = 6
        var base = UInt32(Date().timeIntervalSince1970) - 86_400
        var fires = 0
        var watch: AnyCancellable?
        var consoleCPU: UInt64 = 0
        var consoleFrames = 0
        for i in 0..<(chunks + warmup) {
            if i == warmup {
                ackCPU.removeAll(); ackWall.removeAll(); consoleCPU = 0; consoleFrames = 0
                watch = state.objectWillChange.sink { fires += 1 }
            }
            for r in 0..<records {
                await backfiller.ingest(Self.record(unix: base + UInt32(r)))
                if r % (records / consoles) == 0 {
                    let f = Self.console("BLE: PullStats: Data: \(r), Events: 0, Console: 3, Trim: 0x\(i)")
                    let c0 = Self.threadCPU()
                    router.mirrorStrapConsoleIfPresent(frame: f)
                    consoleCPU += Self.threadCPU() - c0
                    consoleFrames += 1
                    await backfiller.ingest(f)
                }
            }
            endStartCPU = Self.threadCPU()
            endStartWall = DispatchTime.now().uptimeNanoseconds
            await backfiller.ingest(Self.historyEnd(unix: base + UInt32(records), trim: UInt32(1_000 + i)))
            base += UInt32(records)
        }
        watch?.cancel()

        XCTAssertEqual(ackCPU.count, chunks)
        XCTAssertEqual(fires, 0, "an offload chunk must not invalidate LiveState's observers")
        XCTAssertEqual(state.syncChunksThisSession, chunks + warmup)
        XCTAssertEqual(state.decodedChunksThisSession, chunks + warmup)
        XCTAssertEqual(router.takeSuppressedConsoleLines(), (chunks + warmup) * consoles)
        let median = { (v: [UInt64]) in Double(v.sorted()[v.count / 2]) / 1e6 }
        print(String(format: "BENCH ack mainThreadCPUBeforeAck=%.3f ms endToAckWall=%.3f ms (median of %d chunks, %d records)",
                     median(ackCPU), median(ackWall), chunks, records))
        print(String(format: "BENCH liveState objectWillChange=%d over %d chunks (%.2f per chunk)",
                     fires, chunks, Double(fires) / Double(chunks)))
        print(String(format: "BENCH console frame mainThreadCPU=%.2f us (echo off)",
                     Double(consoleCPU) / 1e3 / Double(consoleFrames)))
    }

    /// The Live screen's card holds the tail it draws; this is what the next append then costs.
    func testAppendWhileTheTailIsHeld() {
        let state = LiveState()
        for i in 0..<LiveState.maxLogLines { state.append(log: "line \(i)") }
        var total: UInt64 = 0
        let rounds = 200
        for i in 0..<rounds {
            let held = LiveState.renderedTail(state.log, tailLines: 200)
            let c0 = Self.threadCPU()
            state.append(log: "held \(i)")
            total += Self.threadCPU() - c0
            XCTAssertEqual(held.count, 200)
        }
        print(String(format: "BENCH append with a held slice of the buffer=%.1f us", Double(total) / 1e3 / Double(rounds)))
        total = 0
        for i in 0..<rounds {
            let held = Array(LiveState.renderedTail(state.log, tailLines: 200))
            let c0 = Self.threadCPU()
            state.append(log: "copy \(i)")
            total += Self.threadCPU() - c0
            XCTAssertEqual(held.count, 200)
        }
        print(String(format: "BENCH append with a held copy of the tail=%.1f us", Double(total) / 1e3 / Double(rounds)))
    }
}
