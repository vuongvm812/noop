import XCTest
@testable import Strand
import WhoopProtocol

/// The decisions behind the quieter offload: when the post-offload refresh starts, when the idle watchdog
/// fires, whether the strap console is echoed, and that queued log lines keep their order.
final class OffloadSchedulingTests: XCTestCase {

    private func runs(_ backfilling: Bool, _ pending: Bool, waited: TimeInterval) -> Bool {
        PostOffloadRefreshPolicy.shouldRun(backfilling: backfilling, continuationPending: pending,
                                           waitedSeconds: waited, maxDeferSeconds: 900)
    }

    func testRefreshRunsOnlyWhenTheOffloadIsOver() {
        XCTAssertTrue(runs(false, false, waited: 0))
        XCTAssertFalse(runs(true, false, waited: 0))
        XCTAssertFalse(runs(false, true, waited: 0))
        XCTAssertFalse(runs(true, true, waited: 899))
    }

    func testRefreshCannotBeStarved() {
        XCTAssertTrue(runs(true, false, waited: 900))
        XCTAssertTrue(runs(true, true, waited: 5_000))
    }

    func testIdleDeadlineMovesWithEachFrame() {
        var d = BackfillIdleDeadline()
        d.noteProgress(nowNanos: 100)
        XCTAssertEqual(d.remainingNanos(nowNanos: 100, timeoutNanos: 60), 60)
        d.noteProgress(nowNanos: 150)
        XCTAssertEqual(d.remainingNanos(nowNanos: 160, timeoutNanos: 60), 50)
        XCTAssertNil(d.remainingNanos(nowNanos: 210, timeoutNanos: 60))
        XCTAssertEqual(d.remainingNanos(nowNanos: 140, timeoutNanos: 60), 60)
    }

    @MainActor
    func testStrapConsoleIsCountedUnlessTheConnectionModeIsOn() {
        let state = LiveState()
        let router = FrameRouter(state: state)
        router.family = .whoop5
        let frame = puffinCommandFrame(cmd: 0, seq: 0,
                                       payload: [UInt8](repeating: 0, count: 8) + Array("PullStats: Data: 0".utf8),
                                       type: 50)
        router.echoStrapConsole = { false }
        router.mirrorStrapConsoleIfPresent(frame: frame)
        router.mirrorStrapConsoleIfPresent(frame: frame)
        XCTAssertFalse(state.log.contains { $0.hasPrefix("strap: ") })
        XCTAssertEqual(router.takeSuppressedConsoleLines(), 2)
        XCTAssertEqual(router.takeSuppressedConsoleLines(), 0)

        router.echoStrapConsole = { true }
        router.mirrorStrapConsoleIfPresent(frame: frame)
        XCTAssertTrue(state.log.contains { $0.hasPrefix("strap: ") })
        XCTAssertEqual(router.takeSuppressedConsoleLines(), 0)
    }

    func testQueuedLinesKeepTheirOrderAndReachTheExport() {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = StrapLogArchive(directory: directory)
        let lines = (0..<500).map { "line \($0)" }
        lines.forEach { archive.enqueue($0) }
        XCTAssertEqual(archive.exportText(), lines.joined(separator: "\n"))
    }
}
