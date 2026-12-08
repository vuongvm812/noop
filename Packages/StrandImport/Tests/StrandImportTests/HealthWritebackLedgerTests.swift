import XCTest
@testable import StrandImport

final class HealthWritebackLedgerTests: XCTestCase {
    /// Stands in for HealthKit: what is stored, and what each pass did to it.
    private final class FakeHealth {
        var stored: [String: String] = [:]
        var saved = 0
        var deleteSucceeds = true
        var failSave = false

        func pass(_ ledger: inout HealthWritebackLedger, _ items: [HealthWritebackLedger.Item],
                  removesGone: Bool = false) async throws -> Int {
            try await ledger.reconcile(items, removesGone: removesGone, delete: { keys in
                guard self.deleteSucceeds else { return false }
                for key in keys { self.stored[key] = nil }
                return true
            }, save: { changed in
                if self.failSave { throw CancellationError() }
                for item in changed { self.stored[item.key] = item.content }
                self.saved += changed.count
                return []
            })
        }
    }

    private func item(_ key: String, _ content: String) -> HealthWritebackLedger.Item {
        .init(key: key, content: content)
    }

    func testAnUnchangedSecondRunWritesNothingAndAChangeRewritesOnlyItself() async throws {
        let health = FakeHealth()
        var ledger = HealthWritebackLedger()
        let first = try await health.pass(&ledger, [item("a", "1"), item("b", "2")])
        let second = try await health.pass(&ledger, [item("a", "1"), item("b", "2")])
        let third = try await health.pass(&ledger, [item("a", "1"), item("b", "3")])
        XCTAssertEqual([first, second, third], [2, 0, 1])
        XCTAssertEqual(health.stored, ["a": "1", "b": "3"])
        XCTAssertEqual(health.saved, 3)
    }

    func testAGoneKeyIsDeletedOnlyWhenAsked() async throws {
        let health = FakeHealth()
        var ledger = HealthWritebackLedger()
        _ = try await health.pass(&ledger, [item("a", "1"), item("b", "2")])
        _ = try await health.pass(&ledger, [item("a", "1")])
        XCTAssertEqual(health.stored.count, 2, "an item that merely left the window stays in Health")
        XCTAssertNil(ledger.entries["b"])

        _ = try await health.pass(&ledger, [item("a", "1"), item("b", "2")])
        _ = try await health.pass(&ledger, [item("a", "1")], removesGone: true)
        XCTAssertEqual(health.stored, ["a": "1"])
    }

    func testAFailedSaveOrDeleteIsTriedAgain() async throws {
        let health = FakeHealth()
        var ledger = HealthWritebackLedger()
        health.failSave = true
        do { _ = try await health.pass(&ledger, [item("a", "1")]); XCTFail("expected a throw") } catch {}
        XCTAssertTrue(ledger.entries.isEmpty)

        health.failSave = false
        health.deleteSucceeds = false
        _ = try await health.pass(&ledger, [item("a", "1")])
        XCTAssertEqual(ledger.entries["a"], "", "saved over samples that could not be deleted")
        health.deleteSucceeds = true
        let retried = try await health.pass(&ledger, [item("a", "1")])
        XCTAssertEqual(retried, 1)
    }

    func testAGoneKeyWhoseDeleteFailedIsDeletedLater() async throws {
        let health = FakeHealth()
        var ledger = HealthWritebackLedger()
        _ = try await health.pass(&ledger, [item("a", "1"), item("b", "2")])
        health.deleteSucceeds = false
        _ = try await health.pass(&ledger, [item("a", "1")], removesGone: true)
        XCTAssertEqual(ledger.entries["b"], "")
        health.deleteSucceeds = true
        _ = try await health.pass(&ledger, [item("a", "1")], removesGone: true)
        XCTAssertEqual(health.stored, ["a": "1"])
        XCTAssertNil(ledger.entries["b"])
    }

    func testASaveThatFailsAfterTheDeleteIsTriedAgain() async throws {
        let health = FakeHealth()
        var ledger = HealthWritebackLedger()
        _ = try await health.pass(&ledger, [item("a", "1"), item("b", "2")])
        health.failSave = true
        do {
            _ = try await health.pass(&ledger, [item("a", "3")], removesGone: true)
            XCTFail("expected a throw")
        } catch {}
        XCTAssertTrue(health.stored.isEmpty)
        XCTAssertTrue(ledger.entries.isEmpty)
        health.failSave = false
        let retried = try await health.pass(&ledger, [item("a", "3")], removesGone: true)
        XCTAssertEqual(retried, 1)
        XCTAssertEqual(health.stored, ["a": "3"])
    }

    func testAKeyASaveHandsBackIsNotRecorded() async throws {
        var ledger = HealthWritebackLedger()
        try await ledger.reconcile([item("a", "1"), item("b", "2")], delete: { _ in true }, save: { _ in ["b"] })
        XCTAssertEqual(Array(ledger.entries.keys), ["a"])
    }

    func testHeartRateIsGroupedByHourAndTheOpenMinuteChangesItsHour() {
        let early = HealthWritebackLedger.heartRateHours(
            buckets: [(ts: 3_540, bpm: 60), (ts: 3_600, bpm: 61)], bucketSeconds: 60, now: 3_630)
        XCTAssertEqual(early.map(\.hour), [0, 3_600])
        XCTAssertEqual(early[1].samples, [.init(start: 3_600, end: 3_630, bpm: 61)])

        let later = HealthWritebackLedger.heartRateHours(
            buckets: [(ts: 3_540, bpm: 60), (ts: 3_600, bpm: 61)], bucketSeconds: 60, now: 4_000)
        XCTAssertEqual(later[0].item, early[0].item)
        XCTAssertNotEqual(later[1].item, early[1].item)

        var ledger = HealthWritebackLedger(entries: ["0": "x", "3600": "y"])
        ledger.forgetHeartRateHours(before: 3_600)
        XCTAssertEqual(Array(ledger.entries.keys), ["3600"])
    }

    func testTheFingerprintIsStableAcrossLaunches() {
        XCTAssertEqual(HealthWritebackLedger.fingerprint(""), "cbf29ce484222325")
        XCTAssertEqual(HealthWritebackLedger.fingerprint("a"), "af63dc4c8601ec8c")
    }
}
