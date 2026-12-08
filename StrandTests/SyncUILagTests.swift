import XCTest
import Combine
@testable import Strand
import WhoopProtocol
import WhoopStore

/// The ack goes out as soon as the chunk is durable and before its log lines, the per-chunk counters stay
/// exact while their published copy is throttled, and the log view gets a bounded copy of the tail.
@MainActor
final class SyncUILagTests: XCTestCase {

    private struct Boom: Error {}

    private final class SpyStore: BackfillAtomicStoreWriting {
        var events: [String] = []
        var lines: [String] = []
        var failInsert = false
        var failCursor = false

        private func counts(_ s: Streams) -> (hr: Int, rr: Int, events: Int, battery: Int,
                                              spo2: Int, skinTemp: Int, resp: Int, gravity: Int) {
            (s.hr.count, s.rr.count, 0, 0, 0, 0, 0, 0)
        }
        func insert(_ streams: Streams, deviceId: String) async throws
            -> (hr: Int, rr: Int, events: Int, battery: Int,
                spo2: Int, skinTemp: Int, resp: Int, gravity: Int) {
            if failInsert { throw Boom() }
            events.append("insert")
            return counts(streams)
        }
        func insert(_ streams: Streams, deviceId: String, advancingCursor cursor: String, to value: Int)
            async throws -> (hr: Int, rr: Int, events: Int, battery: Int,
                             spo2: Int, skinTemp: Int, resp: Int, gravity: Int) {
            if failInsert { throw Boom() }
            events.append("insert+cursor")
            return counts(streams)
        }
        func enqueueRawBatch(_ meta: RawBatchMeta, frames: [[UInt8]]) async throws { events.append("raw") }
        func setCursor(_ name: String, _ value: Int) async throws {
            if failCursor { throw Boom() }
            events.append("cursor")
        }
        func cursor(_ name: String) async throws -> Int? { nil }
    }

    private func le32(_ v: UInt32) -> [UInt8] { (0..<4).map { UInt8((v >> (8 * $0)) & 0xFF) } }

    private func end(trim: UInt32) -> [UInt8] {
        frameFromPayload(le32(1_750_000_000) + [0, 0] + le32(0) + le32(trim) + le32(16), type: 49, seq: 0, cmd: 2)
    }

    /// A console frame makes a chunk with no rows, which has a line of its own to log.
    private var console: [UInt8] { frameFromPayload(Array("hello strap".utf8), type: 50, seq: 0, cmd: 0) }

    /// A type-47 record too short to carry a timestamp, so it is rejected.
    private var rejectedRecord: [UInt8] { frameFromPayload([1, 0, 0, 0], type: 47, seq: 99, cmd: 0) }

    private func make(_ store: SpyStore, rawCapture: Bool = false, archive: Bool = false) -> Backfiller {
        var sink: ((_ frames: [[UInt8]], _ trim: UInt32, _ family: DeviceFamily) async -> Bool)?
        if archive { sink = { _, _, _ in store.events.append("archive"); return true } }
        let b = Backfiller(store: store, deviceId: "d",
                           ackTrim: { _, _ in store.events.append("ack") },
                           enableRawCapture: rawCapture,
                           log: { store.events.append("log"); store.lines.append($0) },
                           rejectedSink: sink)
        b.begin(family: .whoop4)
        return b
    }

    /// The events with each run of log lines collapsed to one.
    private func order(_ store: SpyStore) -> [String] {
        store.events.reduce(into: []) { out, e in if !(e == "log" && out.last == "log") { out.append(e) } }
    }

    func testTheAckFollowsThePersistAndPrecedesTheLogLines() async {
        let store = SpyStore()
        let b = make(store)
        for f in [console, end(trim: 10)] { await b.ingest(f) }
        XCTAssertEqual(order(store), ["insert+cursor", "ack", "log"])
    }

    func testTheArchiveAndRawBatchStillComeBeforeTheAck() async {
        let store = SpyStore()
        let b = make(store, rawCapture: true, archive: true)
        for f in [rejectedRecord, end(trim: 10)] { await b.ingest(f) }
        XCTAssertEqual(order(store), ["insert", "archive", "raw", "cursor", "ack", "log"])
    }

    func testAFailedPersistStillLogsAndNeverAcks() async {
        let store = SpyStore()
        store.failInsert = true
        let b = make(store)
        for f in [console, end(trim: 10)] { await b.ingest(f) }
        XCTAssertFalse(store.events.contains("ack"))
        assertDiagnosticsRanOnce(store, before: "failed to persist")
    }

    func testAFailedCursorWriteHoldsTheAck() async {
        let store = SpyStore()
        store.failCursor = true
        let b = make(store, rawCapture: true)   // raw capture writes the cursor on its own
        for f in [console, end(trim: 10)] { await b.ingest(f) }
        XCTAssertEqual(order(store), ["insert", "raw", "log"])
        assertDiagnosticsRanOnce(store, before: "failed to write strap_trim cursor")
    }

    /// The chunk's own lines are written once, ahead of the line that says why the ack is held.
    private func assertDiagnosticsRanOnce(_ store: SpyStore, before failure: String,
                                          file: StaticString = #filePath, line: UInt = #line) {
        let chunk = store.lines.indices.filter { store.lines[$0].contains("carried no sensor records") }
        let held = store.lines.firstIndex { $0.contains(failure) }
        XCTAssertEqual(chunk.count, 1, file: file, line: line)
        guard let c = chunk.first, let held else {
            return XCTFail("missing diagnostics or failure line: \(store.lines)", file: file, line: line)
        }
        XCTAssertLessThan(c, held, file: file, line: line)
    }

    // MARK: - Counters

    func testCountersStayExactWhileThePublishedCopyIsThrottled() async throws {
        let state = LiveState()
        var liveFires = 0, progressFires = 0
        let a = state.objectWillChange.sink { liveFires += 1 }
        let b = state.syncProgress.objectWillChange.sink { progressFires += 1 }
        defer { a.cancel(); b.cancel() }

        for _ in 0..<100 { state.syncChunksThisSession += 1; state.decodedChunksThisSession += 1 }

        XCTAssertEqual(state.syncChunksThisSession, 100)
        XCTAssertEqual(state.decodedChunksThisSession, 100)
        XCTAssertEqual(progressFires, 1, "one leading-edge publish covers the burst")
        try await Task.sleep(nanoseconds: 600_000_000)
        XCTAssertEqual(state.syncProgress.shown, state.syncProgress.counts, "the last count of a burst lands")
        XCTAssertEqual(progressFires, 2)
        XCTAssertEqual(liveFires, 0, "a chunk must not invalidate LiveState's observers")
    }

    func testASessionResetPublishesAtOnce() {
        let state = LiveState()
        state.syncChunksThisSession = 5
        state.consoleChunksThisSession = 2
        state.syncProgress.reset()
        XCTAssertEqual(state.syncProgress.shown, SyncProgress.Counts())
        XCTAssertEqual(state.syncChunksThisSession, 0)
        XCTAssertEqual(state.consoleChunksThisSession, 0)
    }

    // MARK: - Log tail

    func testTheLogFeedHoldsABoundedCopyWithStableIds() async throws {
        let state = LiveState()
        var liveFires = 0
        let watch = state.objectWillChange.sink { liveFires += 1 }
        defer { watch.cancel() }
        let total = LiveState.maxLogLines + 600   // past a trim

        for i in 0..<total { state.append(log: "tail \(i)") }
        try await Task.sleep(nanoseconds: 600_000_000)

        let tail = state.logFeed.snapshot
        XCTAssertEqual(tail.lines.count, LogFeed.tailLines)
        XCTAssertEqual(tail.ids, (total - LogFeed.tailLines)..<total)
        XCTAssertEqual(tail.line(total - 1), "tail \(total - 1)")
        XCTAssertEqual(tail.lines, Array(state.log.suffix(LogFeed.tailLines)))
        XCTAssertEqual(liveFires, 0, "a log line must not invalidate LiveState's observers")

        state.append(log: "one more")
        try await Task.sleep(nanoseconds: 600_000_000)
        XCTAssertEqual(state.logFeed.snapshot.line(total - 1), "tail \(total - 1)", "an append keeps ids")
    }

    // MARK: - Console gate

    /// The cheap check counts exactly the frames the full parse would have counted.
    func testTheCheapConsoleCheckAgreesWithTheFullParse() {
        func oracle(_ f: [UInt8], _ family: DeviceFamily) -> Bool {
            let p = parseFrame(f, family: family)
            guard p.ok, p.typeName == "CONSOLE_LOGS", let t = p.parsed["log"]?.stringValue else { return false }
            return !t.isEmpty
        }
        var frames: [(DeviceFamily, [UInt8])] = []
        for n in 0...48 {
            for fill: UInt8 in [0, 0x41, 0xFF] {
                let payload = [UInt8](repeating: fill, count: n)
                frames.append((.whoop4, frameFromPayload(payload, type: 50, seq: 0, cmd: 0)))
                frames.append((.whoop5, puffinCommandFrame(cmd: 0, seq: 0, payload: payload, type: 50)))
            }
        }
        for (family, frame) in frames {
            var corrupt = frame
            corrupt[corrupt.count - 1] ^= 0xFF
            for f in [frame, corrupt] {
                XCTAssertEqual(FrameRouter.consoleFrameHasText(f, family: family), oracle(f, family),
                               "\(family) \(f.count)B")
            }
        }
    }

    func testAShutEchoGateCountsWithoutLoggingAndAnOpenOneLogs() {
        let state = LiveState()
        let router = FrameRouter(state: state)
        router.family = .whoop4
        router.echoStrapConsole = { false }
        let frame = frameFromPayload([UInt8](repeating: 0x41, count: 20), type: 50, seq: 0, cmd: 0)
        for _ in 0..<7 { router.mirrorStrapConsoleIfPresent(frame: frame) }
        XCTAssertEqual(router.takeSuppressedConsoleLines(), 7)
        XCTAssertTrue(state.log.isEmpty)

        router.echoStrapConsole = { true }
        router.mirrorStrapConsoleIfPresent(frame: frame)
        XCTAssertEqual(router.takeSuppressedConsoleLines(), 0)
        XCTAssertEqual(state.log.filter { $0.hasPrefix("strap: ") }.count, 1)
    }
}
