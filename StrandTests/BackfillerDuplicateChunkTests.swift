import XCTest
@testable import Strand
import WhoopProtocol
import WhoopStore

/// A strap can re-send a chunk it has already been acked for. The copy is acked again, exactly as before,
/// without being decoded or written again; anything that is not a safe copy is stored as usual, and
/// nothing is ever acked that did not persist.
@MainActor
final class BackfillerDuplicateChunkTests: XCTestCase {

    private struct Boom: Error {}

    private final class SpyStore: BackfillAtomicStoreWriting {
        var events: [String] = []
        var failInsert = false

        private func counts(_ s: Streams) -> (hr: Int, rr: Int, events: Int, battery: Int,
                                              spo2: Int, skinTemp: Int, resp: Int, gravity: Int) {
            (s.hr.count, s.rr.count, 0, 0, s.spo2.count, s.skinTemp.count, s.resp.count, s.gravity.count)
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
            events.append("insert+cursor \(value)")
            return counts(streams)
        }
        func enqueueRawBatch(_ meta: RawBatchMeta, frames: [[UInt8]]) async throws { events.append("raw") }
        func setCursor(_ name: String, _ value: Int) async throws { events.append("cursor \(value)") }
        func cursor(_ name: String) async throws -> Int? { nil }
    }

    private func le32(_ v: UInt32) -> [UInt8] { (0..<4).map { UInt8((v >> (8 * $0)) & 0xFF) } }

    private func end(trim: UInt32) -> [UInt8] {
        frameFromPayload(le32(1_750_000_000) + [0, 0] + le32(0) + le32(trim) + le32(16), type: 49, seq: 0, cmd: 2)
    }

    /// A data frame of an arbitrary non-console type; it only has to travel with the chunk.
    private func data(_ byte: UInt8, seq: UInt8 = 0) -> [UInt8] {
        frameFromPayload([byte, 0, 0, 0], type: 48, seq: seq, cmd: 1)
    }
    private func console(_ byte: UInt8) -> [UInt8] {
        frameFromPayload([byte, 0, 0, 0], type: 50, seq: 0, cmd: 0)
    }

    /// A type-47 record too short to carry a timestamp, so it is rejected.
    private func rejectedRecord() -> [UInt8] {
        frameFromPayload([1, 0, 0, 0], type: 47, seq: 99, cmd: 0)
    }

    private func make(_ store: SpyStore, rawCapture: Bool = false,
                      archiveSucceeds: Bool? = nil,
                      acks: @escaping (UInt32, [UInt8]) -> Void) -> Backfiller {
        var sink: ((_ frames: [[UInt8]], _ trim: UInt32, _ family: DeviceFamily) async -> Bool)?
        if let archiveSucceeds {
            sink = { _, _, _ in
                store.events.append("archive")
                return archiveSucceeds
            }
        }
        let b = Backfiller(store: store, deviceId: "d",
                           ackTrim: { trim, endData in store.events.append("ack \(trim)"); acks(trim, endData) },
                           enableRawCapture: rawCapture,
                           rejectedSink: sink)
        b.begin(family: .whoop4)
        return b
    }

    private func send(_ b: Backfiller, _ frames: [[UInt8]]) async {
        for f in frames { await b.ingest(f) }
    }

    func testRowsAndCursorCommitBeforeTheAck() async {
        let store = SpyStore()
        let b = make(store) { _, _ in }
        await send(b, [data(1), end(trim: 10)])
        XCTAssertEqual(store.events, ["insert+cursor 10", "ack 10"])
    }

    func testRawCaptureKeepsTheSeparateOrder() async {
        let store = SpyStore()
        let b = make(store, rawCapture: true) { _, _ in }
        await send(b, [data(1), end(trim: 10)])
        XCTAssertEqual(store.events, ["insert", "raw", "cursor 10", "ack 10"])
    }

    func testRejectsAreArchivedBetweenTheRowsAndTheCursorEveryTime() async {
        let store = SpyStore()
        let b = make(store, archiveSucceeds: true) { _, _ in }
        await send(b, [rejectedRecord(), end(trim: 10)])
        XCTAssertEqual(store.events, ["insert", "archive", "cursor 10", "ack 10"])
        await send(b, [rejectedRecord(), end(trim: 10)])
        XCTAssertEqual(store.events, ["insert", "archive", "cursor 10", "ack 10",
                                      "insert", "archive", "cursor 10", "ack 10"])
        XCTAssertEqual(b.sessionDuplicateChunks, 0)
    }

    func testAFailedArchiveWritesNoCursorAndSendsNoAck() async {
        let store = SpyStore()
        let b = make(store, archiveSucceeds: false) { _, _ in }
        await send(b, [rejectedRecord(), end(trim: 10)])
        XCTAssertEqual(store.events, ["insert", "archive"])
        XCTAssertTrue(b.persistStalled)
        XCTAssertNil(b.lastAckedTrim)
        b.begin(family: .whoop4)
        await send(b, [rejectedRecord(), end(trim: 10)])
        XCTAssertEqual(store.events, ["insert", "archive", "insert", "archive"])
        XCTAssertEqual(b.sessionDuplicateChunks, 0)
    }

    func testOnlyType47ComparesTheByteAfterTheType() {
        func record(type: UInt8, seq: UInt8) -> [UInt8] {
            frameFromPayload([1, 0, 0, 0], type: type, seq: seq, cmd: 0)
        }
        func same(_ type: UInt8, _ a: UInt8, _ b: UInt8) -> Bool {
            Backfiller.sameChunkData([record(type: type, seq: a)], [record(type: type, seq: b)], family: .whoop4)
        }
        XCTAssertTrue(same(47, 24, 24))
        XCTAssertFalse(same(47, 24, 25))
        XCTAssertTrue(same(48, 24, 25))
    }

    func testAChunkWithACorruptFrameIsNotRemembered() async {
        let store = SpyStore()
        let b = make(store) { _, _ in }
        var corrupt = data(1)
        corrupt[corrupt.count - 1] ^= 0xFF
        await send(b, [corrupt, end(trim: 10), corrupt, end(trim: 10)])
        XCTAssertEqual(store.events, ["insert+cursor 10", "ack 10", "insert+cursor 10", "ack 10"])
        XCTAssertEqual(b.sessionDuplicateChunks, 0)
    }

    func testAChunkWithAnImplausibleTimestampIsNotRemembered() async {
        let store = SpyStore()
        let b = make(store) { _, _ in }
        // EVENT whose own timestamp is far before the plausibility floor.
        let stale = frameFromPayload([0] + le32(1_000), type: 48, seq: 0, cmd: 3)
        await send(b, [stale, end(trim: 10), stale, end(trim: 10)])
        XCTAssertEqual(store.events, ["insert+cursor 10", "ack 10", "insert+cursor 10", "ack 10"])
        XCTAssertEqual(b.sessionDroppedImplausible, 2)
        XCTAssertEqual(b.sessionDuplicateChunks, 0)
    }

    func testAReSentChunkIsAckedTheSameWayWithoutBeingStoredAgain() async {
        let store = SpyStore()
        var acked: [[UInt8]] = []
        let b = make(store) { _, endData in acked.append(endData) }
        await send(b, [data(1), console(7), end(trim: 10)])
        // The copy differs only in its sequence byte and in the console text.
        await send(b, [data(1, seq: 9), console(8), end(trim: 10)])
        XCTAssertEqual(store.events, ["insert+cursor 10", "ack 10", "ack 10"])
        XCTAssertEqual(acked.first, acked.last)
        XCTAssertEqual(b.sessionDuplicateChunks, 1)
        XCTAssertEqual(b.lastAckedTrim, 10)
    }

    func testDifferentDataUnderTheSameTrimIsStored() async {
        let store = SpyStore()
        let b = make(store) { _, _ in }
        await send(b, [data(1), end(trim: 10), data(2), end(trim: 10)])
        XCTAssertEqual(store.events, ["insert+cursor 10", "ack 10", "insert+cursor 10", "ack 10"])
        XCTAssertEqual(b.sessionDuplicateChunks, 0)
    }

    func testAFailedPersistIsNeitherAckedNorRemembered() async {
        let store = SpyStore()
        store.failInsert = true
        let b = make(store) { _, _ in }
        await send(b, [data(1), end(trim: 10)])
        XCTAssertEqual(store.events, [])
        XCTAssertTrue(b.persistStalled)
        // The strap re-offers it in the next session, and it is stored then.
        store.failInsert = false
        b.begin(family: .whoop4)
        await send(b, [data(1), end(trim: 10)])
        XCTAssertEqual(store.events, ["insert+cursor 10", "ack 10"])
    }

    func testAStalledSessionAcksNoCopyEither() async {
        let store = SpyStore()
        let b = make(store) { _, _ in }
        await send(b, [data(1), end(trim: 10)])
        store.failInsert = true
        await send(b, [data(2), end(trim: 11)])
        store.failInsert = false
        await send(b, [data(1), end(trim: 10)])
        XCTAssertEqual(store.events.filter { $0.hasPrefix("ack") }, ["ack 10"])
    }

    func testTheCopyIsStillRecognisedInTheNextSession() async {
        let store = SpyStore()
        let b = make(store) { _, _ in }
        await send(b, [data(1), end(trim: 10)])
        b.begin(family: .whoop4)
        await send(b, [data(1), end(trim: 10)])
        XCTAssertEqual(store.events, ["insert+cursor 10", "ack 10", "ack 10"])
    }
}
