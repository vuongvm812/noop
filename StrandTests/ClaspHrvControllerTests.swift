import XCTest
import WhoopProtocol
import WhoopStore
import StrandAnalytics
@testable import Strand

/// The clasp reading end to end with no strap: a fake link whose sync banks real R16 records into a real
/// store.
@MainActor
final class ClaspHrvControllerTests: XCTestCase {

    private final class Clock {
        var now = Date(timeIntervalSince1970: 1_760_000_000)
    }

    private final class FakeStrap: ClaspHrvStrap {
        let deviceId = "my-whoop"
        var canReach = true
        var isSyncing = false
        var lastSyncedAt: TimeInterval?
        var captureMayBeRunning = false
        var starts = 0
        var stops = 0
        var syncs = 0
        var saves = 0
        var deferredStops = 0
        var onSync: (() async -> Void)?
        let db: WhoopStore

        init(db: WhoopStore) { self.db = db }

        func startCapture() -> Bool {
            guard canReach else { return false }
            starts += 1
            captureMayBeRunning = true
            return true
        }
        func stopCapture() -> Bool {
            guard canReach else { return false }
            stops += 1
            captureMayBeRunning = false
            return true
        }
        func stopWhenReachable() { deferredStops += 1 }
        func requestSync() { syncs += 1 }
        func store() async -> WhoopStore? { db }
        func savedReading() async { saves += 1 }
    }

    /// A 66 bpm trace with a little beat-to-beat variation, 500 samples a record.
    private func samples(seconds: Int) -> [Int32] {
        var out = [Int32](repeating: 0, count: seconds * 500)
        var at = 250
        var beat = 0
        while at + 20 < out.count {
            for d in -12...12 {
                let x = Double(d) / 13.0
                out[at + d] = Int32(1200.0 * (1 - x * x))
            }
            at += 455 + [0, 12, -9, 6, -14][beat % 5]
            beat += 1
        }
        // Noise wide enough that no value piles up on the record's extremes, which reads as clipping.
        var state: UInt32 = 7
        for i in out.indices {
            state = state &* 1_103_515_245 &+ 12_345
            out[i] += Int32((state >> 16) % 81) - 40
        }
        return out
    }

    private func bank(_ store: WhoopStore, from start: Int, seconds: Int, averageHR: UInt8) async throws {
        let signal = samples(seconds: seconds)
        let rows = (0..<seconds).map { index -> EcgWaveformSample in
            var b = [UInt8](repeating: 0, count: Whoop5Ecg.r16InnerLength)
            b[0] = 47
            b[1] = 16
            func put(_ value: UInt32, at: Int, bytes: Int) {
                for i in 0..<bytes { b[at + i] = UInt8((value >> (8 * UInt32(i))) & 0xFF) }
            }
            put(UInt32(1000 + index), at: 3, bytes: 4)
            put(UInt32(start + index), at: 7, bytes: 4)
            b[13] = 3
            b[14] = 0x08
            b[19] = averageHR
            put(500, at: 24, bytes: 2)
            for i in 0..<500 {
                let raw = Int(signal[index * 500 + i]) & 0x3FFFF
                b[26 + i * 3] = UInt8(raw >> 16)
                b[27 + i * 3] = UInt8((raw >> 8) & 0xFF)
                b[28 + i * 3] = UInt8(raw & 0xFF)
            }
            return EcgWaveformSample(ts: start + index, sequence: 1000 + index, record: b)
        }
        _ = try await store.insert(Streams(ecgWaveform: rows), deviceId: "my-whoop")
    }

    private func run(_ controller: ClaspHrvController, clock: Clock, seconds: Int) async {
        for _ in 0..<seconds {
            clock.now.addTimeInterval(1)
            await controller.tick()
        }
    }

    /// Wait for the analysis the controller started on its own.
    private func settle(_ controller: ClaspHrvController) async {
        for _ in 0..<500 where controller.state == .analysing {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private func capture(averageHR: UInt8) async throws -> (ClaspHrvController, FakeStrap, Clock) {
        let clock = Clock()
        let strap = FakeStrap(db: try await WhoopStore.inMemory())
        let controller = ClaspHrvController(now: { clock.now })
        let start = Int(clock.now.timeIntervalSince1970)
        controller.start(strap, ticks: false)
        await run(controller, clock: clock, seconds: 60)
        XCTAssertEqual(controller.state, .syncing(elapsed: 0))
        XCTAssertEqual([strap.starts, strap.stops, strap.syncs], [1, 1, 1])
        XCTAssertFalse(strap.captureMayBeRunning)
        // No record yet: still waiting, and no figure.
        await run(controller, clock: clock, seconds: 3)
        XCTAssertEqual(controller.state, .syncing(elapsed: 3))
        try await bank(strap.db, from: start, seconds: 60, averageHR: averageHR)
        strap.lastSyncedAt = clock.now.timeIntervalSince1970
        await run(controller, clock: clock, seconds: 3)
        await settle(controller)
        return (controller, strap, clock)
    }

    func testSyncedEcgBecomesAReadingAndIsSavedUnderTheClaspSource() async throws {
        let (controller, strap, _) = try await capture(averageHR: 66)
        guard case .result(let result) = controller.state else { return XCTFail("\(controller.state)") }
        XCTAssertEqual(result.reading.meanHr, 66, accuracy: 2)
        XCTAssertGreaterThan(result.reading.rmssd, 5)
        let before = try await strap.db.metricSeries(deviceId: "ecg-clasp", key: "hrv_snapshot",
                                                     from: "0000", to: "9999")
        XCTAssertTrue(before.isEmpty, "nothing is saved until the user saves")

        await controller.save()
        let points = try await strap.db.metricSeries(deviceId: "ecg-clasp", key: "hrv_snapshot",
                                                     from: "0000", to: "9999")
        XCTAssertEqual(points.map(\.value), [result.reading.rmssd])
        let manual = try await strap.db.metricSeries(deviceId: "manual-hrv", key: "hrv_snapshot",
                                                     from: "0000", to: "9999")
        XCTAssertTrue(manual.isEmpty)
        let row = try await strap.db.ecgCaptures(deviceId: "my-whoop")[0]
        XCTAssertEqual(row.hrvRmssd, result.reading.rmssd)
        XCTAssertEqual(row.hrvSdnn, result.reading.sdnn)
        XCTAssertEqual(row.hrvBeats, result.reading.beats)
        XCTAssertEqual(strap.saves, 1)
    }

    func testUncalibratedCaptureFailsAndSavesNothing() async throws {
        let (controller, strap, _) = try await capture(averageHR: 0)
        XCTAssertEqual(controller.state, .failed(.uncalibrated(.noReference)))
        await controller.save()
        XCTAssertEqual(strap.saves, 0)
    }

    func testSyncThatNeverDeliversTimesOutAfterAskingAgain() async throws {
        let clock = Clock()
        let strap = FakeStrap(db: try await WhoopStore.inMemory())
        let controller = ClaspHrvController(now: { clock.now })
        controller.start(strap, ticks: false)
        await run(controller, clock: clock, seconds: 60 + ClaspHrvFlow.syncTimeoutSeconds)
        XCTAssertEqual(controller.state, .failed(.syncTimedOut))
        XCTAssertGreaterThan(strap.syncs, 1)
    }

    func testCancelAndBackgroundSendStop() async throws {
        let strap = FakeStrap(db: try await WhoopStore.inMemory())
        let controller = ClaspHrvController()
        controller.start(strap, ticks: false)
        controller.cancel()
        XCTAssertEqual(strap.stops, 1)
        XCTAssertFalse(strap.captureMayBeRunning)
        controller.start(strap, ticks: false)
        controller.backgrounded()
        XCTAssertEqual(strap.stops, 2)
        XCTAssertEqual(controller.state, .failed(.interrupted))
    }

    func testUndeliveredStopIsHandedOverAndOutlivesDismissal() async throws {
        let clock = Clock()
        let strap = FakeStrap(db: try await WhoopStore.inMemory())
        let controller = ClaspHrvController(now: { clock.now })
        controller.start(strap, ticks: false)
        strap.canReach = false
        await run(controller, clock: clock, seconds: 60)
        XCTAssertEqual(controller.state, .failed(.stopNotDelivered))
        XCTAssertEqual(strap.deferredStops, 1)
        controller.cancel()
        XCTAssertEqual(strap.deferredStops, 2)
        XCTAssertTrue(strap.captureMayBeRunning)
    }

    func testInterruptedUndeliveredStopIsHandedOverAndTheTickSendsNothing() async throws {
        let strap = FakeStrap(db: try await WhoopStore.inMemory())
        let controller = ClaspHrvController()
        controller.start(strap, ticks: false)
        strap.canReach = false
        controller.backgrounded()
        XCTAssertEqual(controller.state, .failed(.interrupted))
        XCTAssertEqual(strap.deferredStops, 1)
        strap.canReach = true
        await controller.tick()
        controller.cancel()
        XCTAssertEqual(strap.stops, 0)
    }

    func testACaptureAlreadyRunningIsNeitherStartedNorStopped() async throws {
        let strap = FakeStrap(db: try await WhoopStore.inMemory())
        strap.captureMayBeRunning = true
        let controller = ClaspHrvController()
        controller.start(strap, ticks: false)
        XCTAssertEqual(controller.state, .failed(.captureAlreadyRunning))
        controller.backgrounded()
        controller.cancel()
        XCTAssertEqual([strap.starts, strap.stops, strap.deferredStops, strap.syncs], [0, 0, 0, 0])
        XCTAssertTrue(strap.captureMayBeRunning)
    }

    /// Run the capture window, then jump past the sync timeout as a suspended app would, and poll once.
    private func wakeAfterTimeout(banking seconds: Int, syncCompleted: Bool) async throws -> ClaspHrvController {
        let clock = Clock()
        let strap = FakeStrap(db: try await WhoopStore.inMemory())
        let controller = ClaspHrvController(now: { clock.now })
        let start = Int(clock.now.timeIntervalSince1970)
        controller.start(strap, ticks: false)
        await run(controller, clock: clock, seconds: 60)
        if seconds > 0 { try await bank(strap.db, from: start, seconds: seconds, averageHR: 66) }
        clock.now.addTimeInterval(600)
        if syncCompleted { strap.lastSyncedAt = clock.now.timeIntervalSince1970 }
        await controller.tick()
        await settle(controller)
        return controller
    }

    func testStoredRecordsAreAnalysedEvenPastTheTimeout() async throws {
        for completed in [false, true] {
            let controller = try await wakeAfterTimeout(banking: 60, syncCompleted: completed)
            guard case .result = controller.state else { return XCTFail("\(controller.state)") }
        }
    }

    func testTimeoutReasonFollowsWhatArrived() async throws {
        let empty = try await wakeAfterTimeout(banking: 0, syncCompleted: true)
        XCTAssertEqual(empty.state, .failed(.noEcgStored))
        let partial = try await wakeAfterTimeout(banking: 20, syncCompleted: false)
        XCTAssertEqual(partial.state, .failed(.syncTimedOut))
    }

    func testAnEarlierLongerCaptureDoesNotStandInForThisOne() async throws {
        let clock = Clock()
        let strap = FakeStrap(db: try await WhoopStore.inMemory())
        let controller = ClaspHrvController(now: { clock.now })
        let start = Int(clock.now.timeIntervalSince1970)
        // Ends inside the lead slack, far enough before this one to be its own stored capture.
        try await bank(strap.db, from: start - 100, seconds: 97, averageHR: 0)
        controller.start(strap, ticks: false)
        await run(controller, clock: clock, seconds: 60)
        try await bank(strap.db, from: start + 8, seconds: 52, averageHR: 66)
        strap.lastSyncedAt = clock.now.timeIntervalSince1970
        await run(controller, clock: clock, seconds: 3)
        await settle(controller)
        let rows = try await strap.db.ecgCaptures(deviceId: "my-whoop")
        XCTAssertEqual(rows.map(\.recordCount), [52, 97])
        guard case .result(let result) = controller.state else { return XCTFail("\(controller.state)") }
        XCTAssertEqual(result.reading.meanHr, 66, accuracy: 2)
    }

    func testStopRetryWaitsForTheStrapThenEnds() async throws {
        let retry = ClaspHrvStopRetry(interval: 0.01)
        var running = true
        var reachable = false
        var stops = 0
        retry.begin(mayBeRunning: { running }, canReach: { reachable }, stop: { stops += 1; running = false })
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(stops, 0)
        reachable = true
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(stops, 1)
        running = true
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(stops, 1, "the task has ended")
    }

    func testCancelledStopRetrySendsNothing() async throws {
        let retry = ClaspHrvStopRetry(interval: 0.01)
        var stops = 0
        retry.begin(mayBeRunning: { true }, canReach: { true }, stop: { stops += 1 })
        retry.cancel()
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(stops, 0)
    }
}
