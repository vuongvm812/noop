import XCTest
import GRDB
import WhoopProtocol
@testable import WhoopStore

/// A remembered fingerprint must always equal the one a fresh connection computes, whatever was written, by
/// whichever store on the file.
final class StreamFingerprintMemoTests: XCTestCase {
    private let day = 86_400
    private let base = 1_780_000_000
    private var path = ""

    override func setUp() {
        path = FileManager.default.temporaryDirectory.appendingPathComponent("memo-\(UUID().uuidString).sqlite").path
    }

    override func tearDown() {
        for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + suffix) }
    }

    private func streams(_ from: Int, count: Int = 50, channel: RRSourceChannel? = nil) -> Streams {
        Streams(hr: (0..<count).map { HRSample(ts: from + $0, bpm: 60) },
                rr: (0..<count).map { RRInterval(ts: from + $0, rrMs: 900, srcChannel: channel) },
                gravity: (0..<count).map { GravitySample(ts: from + $0, x: 0, y: 0, z: 1) })
    }

    private func all(_ store: WhoopStore) async throws -> [String] {
        var out: [String] = []
        for device in ["my-whoop", "other"] {
            for d in 0..<4 {
                let from = base + d * day, to = from + day - 1
                let hr = try await store.hrFingerprint(deviceId: device, from: from, to: to)
                out.append("\(hr.count):\(hr.maxTs)")
                out.append(try await store.dayStreamFingerprint(deviceId: device, from: from, to: to))
            }
        }
        return out
    }

    /// What the queries say with nothing remembered.
    private func assertExact(_ store: WhoopStore, _ step: String, line: UInt = #line) async throws -> [String] {
        let remembered = try await all(store)
        let raw = try DatabaseQueue(path: path)
        let fresh = try await all(WhoopStore(preMigrated: raw))
        try raw.close()
        XCTAssertEqual(remembered, fresh, step, line: line)
        return remembered
    }

    func testEveryKindOfWriteIsSeenFromEitherStore() async throws {
        let reader = try await WhoopStore(path: path), writer = try await WhoopStore(path: path)
        for id in ["my-whoop", "other"] { try await writer.upsertDevice(id: id, mac: nil, name: id) }
        for d in 0..<3 { try await writer.insert(streams(base + d * day), deviceId: "my-whoop") }
        var last = try await assertExact(reader, "seed")
        func step(_ name: String, changes: Bool = true, _ write: () async throws -> Void) async throws {
            try await write()
            let now = try await assertExact(reader, name)
            XCTAssertEqual(now != last, changes, name)
            last = now
        }
        try await step("insert by the other store") { try await writer.insert(self.streams(self.base + 100), deviceId: "my-whoop") }
        try await step("insert by this store") { try await reader.insert(self.streams(self.base + 200), deviceId: "my-whoop") }
        try await step("duplicate", changes: false) { try await writer.insert(self.streams(self.base + 200), deviceId: "my-whoop") }
        try await step("another device") { try await writer.insert(self.streams(self.base), deviceId: "other") }
        try await step("beat tagged outside every window, a device-wide fact") {
            try await writer.insert(self.streams(self.base + 30 * self.day, channel: .whoop5Historical), deviceId: "my-whoop")
        }
        try await step("beats flagged in place") {
            try writer.registryWriter.write { try $0.execute(sql: "UPDATE rrInterval SET tsSuspect = 1 WHERE ts = ?", arguments: [self.base]) }
        }
        try await step("rolled back", changes: false) {
            struct Stop: Error {}
            try? writer.registryWriter.write { db in
                try db.execute(sql: "DELETE FROM hrSample")
                throw Stop()
            }
        }
        try await step("rows moved to another device") {
            try writer.registryWriter.write { try $0.execute(sql: "UPDATE gravitySample SET deviceId = 'other' WHERE ts >= ?", arguments: [self.base + self.day]) }
        }
        try await step("delete") {
            try writer.registryWriter.write { try $0.execute(sql: "DELETE FROM hrSample WHERE ts < ?", arguments: [self.base + 10]) }
        }
        try await step("delete of a whole table") {
            try writer.registryWriter.write { try $0.execute(sql: "DELETE FROM gravitySample") }
        }
        try await step("every row of the device") {
            try DeviceRegistryStore(dbQueue: writer.registryWriter).deleteAllData(deviceId: "my-whoop")
        }
        try await step("rows back, untagged") { try await writer.insert(self.streams(self.base), deviceId: "my-whoop") }
        try await step("tagged outside every window again") {
            try await writer.insert(self.streams(self.base + 30 * self.day, channel: .whoop5Historical), deviceId: "my-whoop")
        }
        try await step("registry") {
            try writer.registryWriter.write { try $0.execute(sql: "UPDATE pairedDevice SET model = 'WHOOP 4.0' WHERE id = 'my-whoop'") }
        }
    }

    func testOnlyTheWindowARowLandsInIsCountedAgain() async throws {
        let store = try await WhoopStore(path: path)
        try await store.upsertDevice(id: "my-whoop", mac: nil, name: "WHOOP")
        for d in 0..<3 { try await store.insert(streams(base + d * day), deviceId: "my-whoop") }
        _ = try await all(store)
        try await store.insert(streams(base + 2 * day + 500), deviceId: "my-whoop")
        let memo = await store.streamFingerprints
        func remembered(_ d: Int, _ kind: StreamFingerprintMemo.Kind) throws -> Bool {
            let key = StreamFingerprintMemo.Key(kind: kind, deviceId: "my-whoop", from: base + d * day, to: base + (d + 1) * day - 1)
            if case .hit = try memo.lookup(key, in: store.registryWriter) { return true }
            return false
        }
        for kind in [StreamFingerprintMemo.Kind.heartRate, .dayStreams] {
            XCTAssertTrue(try remembered(0, kind))
            XCTAssertTrue(try remembered(1, kind))
            XCTAssertFalse(try remembered(2, kind))
        }
    }

    /// Other connections can see a commit before SQLite reports it finished.
    func testNothingIsAnsweredFromMemoryDuringACommit() async throws {
        final class Probe: TransactionObserver {
            var duringCommit: (() -> Void)?
            func observes(eventsOfKind eventKind: DatabaseEventKind) -> Bool { true }
            func databaseDidChange(with event: DatabaseEvent) {}
            func databaseWillCommit() throws { duringCommit?() }
            func databaseDidCommit(_ db: Database) {}
            func databaseDidRollback(_ db: Database) {}
        }
        let store = try await WhoopStore(path: path)
        try await store.upsertDevice(id: "my-whoop", mac: nil, name: "WHOOP")
        let memo = await store.streamFingerprints
        let key = StreamFingerprintMemo.Key(kind: .heartRate, deviceId: "my-whoop", from: base, to: base + day)
        _ = try await store.hrFingerprint(deviceId: "my-whoop", from: base, to: base + day)
        guard case .hit = try memo.lookup(key, in: store.registryWriter) else { return XCTFail("not remembered") }
        // Added after the memo's own observers, so it runs once they have announced the commit.
        let probe = Probe()
        store.registryWriter.add(transactionObserver: probe)
        var seen: StreamFingerprintMemo.Lookup?
        probe.duringCommit = { seen = try? memo.lookup(key, in: store.registryWriter) }
        try await store.insert(streams(base), deviceId: "my-whoop")
        guard case .miss(epoch: nil) = seen else { return XCTFail("answered from memory during a commit") }
        probe.duringCommit = nil
        let after = try await store.hrFingerprint(deviceId: "my-whoop", from: base, to: base + day)
        XCTAssertEqual(after.count, 50)
        guard case .hit = try memo.lookup(key, in: store.registryWriter) else { return XCTFail("commit never ended") }
    }

    /// An answer computed before a change was applied must not be kept after it.
    func testAnAnswerOvertakenByAWriteIsNotKept() async throws {
        let store = try await WhoopStore(path: path)
        try await store.upsertDevice(id: "my-whoop", mac: nil, name: "WHOOP")
        let memo = await store.streamFingerprints
        let key = StreamFingerprintMemo.Key(kind: .heartRate, deviceId: "my-whoop", from: base, to: base + day)
        guard case .miss(let epoch) = try memo.lookup(key, in: store.registryWriter) else { return XCTFail("empty memo hit") }
        try await store.insert(streams(base), deviceId: "my-whoop")
        _ = try memo.lookup(key, in: store.registryWriter)
        memo.store("0:0", for: key, epoch: epoch)
        guard case .miss = try memo.lookup(key, in: store.registryWriter) else { return XCTFail("stale answer kept") }
    }
}
