import XCTest
@testable import Strand

final class ManualSyncTests: XCTestCase {

    func testJobsFollowTheActiveDeviceAndWhatElseIsAvailable() {
        XCTAssertEqual(ManualSync.jobs(source: .whoop, hasInactiveGarminWatch: false, canImportAppleHealth: false),
                       [.device(.whoop)])
        XCTAssertEqual(ManualSync.jobs(source: .whoop, hasInactiveGarminWatch: true, canImportAppleHealth: true),
                       [.device(.whoop), .inactiveGarminWatch, .appleHealthImport])
        XCTAssertEqual(ManualSync.jobs(source: .garmin, hasInactiveGarminWatch: false, canImportAppleHealth: false),
                       [.device(.garmin)])
        XCTAssertEqual(ManualSync.jobs(source: .oura, hasInactiveGarminWatch: false, canImportAppleHealth: false),
                       [.device(.oura)])
        XCTAssertEqual(ManualSync.jobs(source: .none, hasInactiveGarminWatch: false, canImportAppleHealth: true),
                       [.appleHealthImport])
        XCTAssertEqual(ManualSync.jobs(source: .huawei, hasInactiveGarminWatch: false, canImportAppleHealth: false),
                       [])
    }

    /// Feeds the waiter one poll at a time from `busy` and returns when and why the recompute came due.
    private func run(busy: (TimeInterval) -> Bool) -> (due: ManualSync.Due, at: TimeInterval) {
        var waiter = ManualSync.Waiter()
        var t: TimeInterval = 0
        while true {
            if let due = waiter.observe(busy: busy(t), elapsed: t) { return (due, t) }
            t += ManualSync.pollSeconds
        }
    }

    /// HISTORY_COMPLETE (rows or none), the idle timeout, an abort and a dropped link all end the same
    /// way: `backfilling` goes false and stays false.
    func testEveryOffloadExitRecomputes() {
        for end in [1.0, 60.0, 240.0] {
            let result = run { $0 < end }
            XCTAssertEqual(result.due, .quiet)
            XCTAssertEqual(result.at, end + ManualSync.quietSeconds)
        }
    }

    func testADeclinedRequestRecomputes() {
        let result = run { _ in false }
        XCTAssertEqual(result.due, .quiet)
        XCTAssertEqual(result.at, ManualSync.quietSeconds)
    }

    func testAnAutoContinueGapDoesNotEndTheWait() {
        let result = run { $0 < 10 || ($0 >= 11 && $0 < 20) }
        XCTAssertEqual(result.at, 20 + ManualSync.quietSeconds)
    }

    func testASyncThatNeverEndsStillRecomputes() {
        let result = run { _ in true }
        XCTAssertEqual(result.due, .timedOut)
        XCTAssertEqual(result.at, ManualSync.timeoutSeconds)
    }

    func testKickLineNamesOnlyWhatStarted() {
        XCTAssertEqual(ManualSync.kickLine(started: [.device(.whoop), .appleHealthImport]),
                       "Sync: manual — kicked WHOOP, Apple Health import")
        XCTAssertEqual(ManualSync.kickLine(started: []),
                       "Sync: manual — no device sync or import could be started")
    }

    func testKickLineSaysWhatWasAlreadyRunningOrParked() {
        XCTAssertEqual(ManualSync.kickLine(started: [.appleHealthImport], alreadyRunning: [.device(.whoop)]),
                       "Sync: manual — kicked Apple Health import; already running: WHOOP")
        XCTAssertEqual(ManualSync.kickLine(started: [], waitingForStrap: true),
                       "Sync: manual — WHOOP sync request is waiting for the strap")
    }

    func testOnlyAnIdleSyncStartsARound() {
        XCTAssertEqual(ManualSync.admit(.idle, followUpQueued: false), .start)
        XCTAssertEqual(ManualSync.admit(.awaitingJobs, followUpQueued: false), .covered)
        XCTAssertEqual(ManualSync.admit(.awaitingJobs, followUpQueued: true), .covered)
    }

    func testRepeatedRequestsDuringARecomputeCoalesceIntoOneFollowUp() {
        var queued = false
        var followUps = 0
        for _ in 0..<5 {
            if ManualSync.admit(.recomputing, followUpQueued: queued) == .followUp {
                queued = true
                followUps += 1
            }
        }
        XCTAssertEqual(followUps, 1)
    }

    func testAFoldedRequestSaysWhatWillHappen() {
        XCTAssertNil(ManualSync.admissionLine(.start, phase: .idle))
        XCTAssertEqual(ManualSync.admissionLine(.covered, phase: .awaitingJobs),
                       "Sync: manual — already in flight; its recompute covers this request")
        XCTAssertEqual(ManualSync.admissionLine(.followUp, phase: .recomputing),
                       "Sync: manual — recompute running; one more round follows it")
        XCTAssertEqual(ManualSync.admissionLine(.covered, phase: .recomputing),
                       "Sync: manual — a follow-up round is already queued")
    }

    func testTheSpinnerGoesOnceTheRequestIsTaken() {
        XCTAssertFalse(ManualSync.spinnerReleaseDue(requestTaken: true, roundFinished: false, elapsed: 0))
        XCTAssertTrue(ManualSync.spinnerReleaseDue(requestTaken: true, roundFinished: false,
                                                   elapsed: ManualSync.minSpinSeconds))
    }

    func testAnUntakenRequestHoldsTheSpinnerOnlyToTheBound() {
        XCTAssertFalse(ManualSync.spinnerReleaseDue(requestTaken: false, roundFinished: false,
                                                    elapsed: ManualSync.maxSpinSeconds - 0.1))
        XCTAssertTrue(ManualSync.spinnerReleaseDue(requestTaken: false, roundFinished: false,
                                                   elapsed: ManualSync.maxSpinSeconds))
        XCTAssertTrue(ManualSync.spinnerReleaseDue(requestTaken: false, roundFinished: true, elapsed: 0))
        XCTAssertLessThan(ManualSync.maxSpinSeconds, ManualSync.timeoutSeconds)
    }

    func testTheTimingLineNamesEveryStep() {
        var t = ManualSync.Timings()
        t.offload = .took(milliseconds: 4_210)
        t.healthImport = .running
        t.wait = .took(milliseconds: 4_300)
        t.recompute = .took(milliseconds: 900)
        t.total = .took(milliseconds: 5_400)
        XCTAssertEqual(ManualSync.timingLine(t),
                       "Sync: manual timing offload=4210ms healthImport=running garminCloud=- garminWatch=- "
                       + "wait=4300ms recompute=900ms race=- publish=- writeBack=- total=5400ms")
    }
}
