import XCTest
@testable import Strand
import WhoopProtocol
import WhoopStore

/// Microbenchmarks for the history-offload main-thread cost. They print numbers (`BENCH …`) rather than
/// asserting a time budget, which would be flaky across machines.
final class OffloadBenchmarkTests: XCTestCase {

    /// A real WHOOP 5.0 v18 historical record (the `Whoop5HistoricalTests` fixture).
    private static let v18Hex = "aa01740001003fb12f1280733d8401b69f266a66460066025a0265020000000000007b0a8d656463ff0012163cf6a439bf2924fd3ed763fe3e3200aa000000000000000000f7000901f10b0007010c020c00000000000000000000000000000000000000000000000100656f1e1e0000009d61a7c00000003e862817"

    private static func bytes(_ hex: String) -> [UInt8] {
        let c = Array(hex)
        return stride(from: 0, to: c.count, by: 2).map { UInt8(String(c[$0...$0 + 1]), radix: 16)! }
    }

    private static func le32(_ v: UInt32) -> [UInt8] { (0..<4).map { UInt8((v >> (8 * $0)) & 0xFF) } }

    /// The fixture record re-dated to `unix`, with its CRC32 recomputed.
    private static func record(unix: UInt32) -> [UInt8] {
        var f = bytes(v18Hex)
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

    private static func mainThreadCPUNanos() -> UInt64 { clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) }

    @MainActor
    func testPerChunkMainThreadTime() async throws {
        let store = try await WhoopStore.inMemory()
        let state = LiveState()
        let router = FrameRouter(state: state)
        router.family = .whoop5
        var acks = 0
        let backfiller = Backfiller(store: store, deviceId: "bench", ackTrim: { _, _ in acks += 1 },
                                    log: { state.append(log: $0) })
        backfiller.begin(family: .whoop5)

        let chunks = 200, warmup = 10, records = 60, consoles = 6
        var base = UInt32(Date().timeIntervalSince1970) - 86_400
        var frameSets: [[[UInt8]]] = []
        for i in 0..<(chunks + warmup) {
            var frames: [[UInt8]] = []
            for r in 0..<records {
                frames.append(Self.record(unix: base + UInt32(r)))
                if r % (records / consoles) == 0 {
                    frames.append(Self.console("BLE: PullStats: Data: \(r), Events: 0, Console: 3, Trim: 0x\(i)"))
                }
            }
            frames.append(Self.historyEnd(unix: base + UInt32(records), trim: UInt32(1_000 + i)))
            frameSets.append(frames)
            base += UInt32(records)
        }

        var cpu: UInt64 = 0, wall: UInt64 = 0
        for (i, frames) in frameSets.enumerated() {
            let c0 = Self.mainThreadCPUNanos(), w0 = DispatchTime.now().uptimeNanoseconds
            for f in frames {
                router.mirrorStrapConsoleIfPresent(frame: f)
                await backfiller.ingest(f)
            }
            guard i >= warmup else { continue }
            cpu += Self.mainThreadCPUNanos() - c0
            wall += DispatchTime.now().uptimeNanoseconds - w0
        }
        XCTAssertEqual(acks, chunks + warmup)
        XCTAssertEqual(backfiller.sessionRowsPersisted > 0, true)
        print(String(format: "BENCH chunk mainThreadCPU=%.3f ms wall=%.3f ms (%d records + %d console, rows=%d)",
                     Double(cpu) / 1e6 / Double(chunks), Double(wall) / 1e6 / Double(chunks),
                     records, consoles, backfiller.sessionRowsPersisted))
    }

    /// End to end on the real store: a 5/MG chunk, then the same chunk again as the strap re-sends it.
    @MainActor
    func testAReSentChunkAgainstTheRealStore() async throws {
        let store = try await WhoopStore.inMemory()
        var acks: [UInt32] = []
        let backfiller = Backfiller(store: store, deviceId: "bench", ackTrim: { trim, _ in acks.append(trim) })
        backfiller.begin(family: .whoop5)
        let base = UInt32(Date().timeIntervalSince1970) - 86_400
        let chunk = (0..<60).map { Self.record(unix: base + UInt32($0)) }
            + [Self.console("BLE: PullStats: Data: 60"), Self.historyEnd(unix: base + 60, trim: 84_493)]
        for f in chunk { await backfiller.ingest(f) }
        let rows = backfiller.sessionRowsPersisted
        for f in chunk { await backfiller.ingest(f) }
        XCTAssertGreaterThan(rows, 0)
        XCTAssertEqual(backfiller.sessionRowsPersisted, rows)
        XCTAssertEqual(backfiller.sessionDuplicateChunks, 1)
        XCTAssertEqual(acks, [84_493, 84_493])
        let cursor = try await store.cursor("strap_trim")
        XCTAssertEqual(cursor, 84_493)
    }

    func testRedactPiiThroughput() {
        let lines = [
            "[18:01:36] Backfill: hist clock chunk=4 offset=+0s staleGate=closed rr=34 secs=23 pack=1.48",
            "strap: BLE: PullStats: Data: 60, Events: 2, Console: 13",
            "[18:01:34] → Historical Data Result ack #1 payload=01d740010003000000 (puffin)",
            "Discovered Ryan's WHOOP 4.0 (5A3B9C1D-1111-2222-3333-444455556666) rssi -60",
            "device whoop-4C1594026-noop at AA:BB:CC:DD:EE:FF",
        ]
        let rounds = 4_000
        let t0 = DispatchTime.now().uptimeNanoseconds
        var total = 0
        for _ in 0..<rounds { for l in lines { total += LiveState.redactPii(l).utf8.count } }
        let secs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e9
        XCTAssertGreaterThan(total, 0)
        print(String(format: "BENCH redactPii %.0f lines/s (%.2f us/line)",
                     Double(rounds * lines.count) / secs, secs * 1e6 / Double(rounds * lines.count)))
    }
}
