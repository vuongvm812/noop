import XCTest
import StrandAnalytics
@testable import Strand

final class ClaspHrvFlowTests: XCTestCase {
    private let result = ClaspHrvFlow.Result(
        reading: EcgHrv.Reading(rmssd: 30, sdnn: 40, meanHr: 60, beats: 55, usableSeconds: 55),
        day: "2026-01-01")

    /// Drive a flow from idle into the named stage.
    private func flow(_ events: [ClaspHrvFlow.Event]) -> ClaspHrvFlow {
        var flow = ClaspHrvFlow()
        for event in events { _ = flow.handle(event) }
        return flow
    }

    private var capturing: [ClaspHrvFlow.Event] { [.start] }
    private var stopping: [ClaspHrvFlow.Event] { capturing + [.tick(elapsed: 60, syncCompleted: false)] }
    private var syncing: [ClaspHrvFlow.Event] { stopping + [.stopped(delivered: true)] }
    private var analysing: [ClaspHrvFlow.Event] { syncing + [.recordsReady] }

    func testTheWholeRun() {
        var f = ClaspHrvFlow()
        XCTAssertEqual(f.handle(.start), [.startCapture])
        XCTAssertEqual(f.state, .liveCapture(remaining: 60))
        XCTAssertEqual(f.handle(.tick(elapsed: 59, syncCompleted: false)), [])
        XCTAssertEqual(f.state, .liveCapture(remaining: 1))
        XCTAssertEqual(f.handle(.tick(elapsed: 61, syncCompleted: false)), [.sendStop])
        XCTAssertEqual(f.state, .stopping)
        XCTAssertEqual(f.handle(.stopped(delivered: true)), [.requestSync])
        XCTAssertEqual(f.state, .syncing(elapsed: 0))
        XCTAssertEqual(f.handle(.tick(elapsed: 12, syncCompleted: false)), [])
        XCTAssertEqual(f.state, .syncing(elapsed: 12))
        XCTAssertEqual(f.handle(.recordsReady), [.analyse])
        XCTAssertEqual(f.state, .analysing)
        XCTAssertEqual(f.handle(.analysed(result)), [])
        XCTAssertEqual(f.state, .result(result))
        XCTAssertEqual(f.handle(.start), [.startCapture])
    }

    func testRefusedStartAndUndeliveredStop() {
        XCTAssertEqual(flow(capturing + [.startRefused]).state, .failed(.cannotStart))
        XCTAssertEqual(flow(stopping + [.stopped(delivered: false)]).state, .failed(.stopNotDelivered))
    }

    func testSyncTimeout() {
        let late = ClaspHrvFlow.Event.tick(elapsed: ClaspHrvFlow.syncTimeoutSeconds, syncCompleted: false)
        XCTAssertEqual(flow(syncing + [late]).state, .failed(.syncTimedOut))
        let empty = ClaspHrvFlow.Event.tick(elapsed: ClaspHrvFlow.syncTimeoutSeconds, syncCompleted: true)
        XCTAssertEqual(flow(syncing + [empty]).state, .failed(.noEcgStored))
    }

    func testTimeoutBlamesAnEmptySyncOnlyWhenNothingArrived() {
        let late = ClaspHrvFlow.syncTimeoutSeconds
        for (completed, arrived, failure) in [(true, false, ClaspHrvFlow.Failure.noEcgStored),
                                              (true, true, .syncTimedOut),
                                              (false, false, .syncTimedOut),
                                              (false, true, .syncTimedOut)] {
            let tick = ClaspHrvFlow.Event.tick(elapsed: late, syncCompleted: completed, recordsArrived: arrived)
            XCTAssertEqual(flow(syncing + [tick]).state, .failed(failure), "\(completed) \(arrived)")
        }
    }

    func testAnAlreadyRunningCaptureIsLeftAlone() {
        var f = flow(capturing)
        XCTAssertEqual(f.handle(.captureAlreadyRunning), [])
        XCTAssertEqual(f.state, .failed(.captureAlreadyRunning))
        XCTAssertEqual(f.handle(.backgrounded), [])
        XCTAssertEqual(f.handle(.cancel), [])
        XCTAssertEqual(f.state, .idle)
    }

    func testPreselectionLeavesAReadingInProgressAlone() {
        func pick(_ button: EcgHomeCardLogic.CaptureButton, chose: Bool = false, wristIdle: Bool = true,
                  clasp: ClaspHrvFlow.State = .idle) -> Bool? {
            HrvReadingEntry.preselection(button, userChose: chose, wristIdle: wristIdle, clasp: clasp)
        }
        XCTAssertEqual(pick(.capture), true)
        XCTAssertEqual(pick(.needsConnection), false)
        XCTAssertNil(pick(.capture, chose: true))
        XCTAssertNil(pick(.capture, wristIdle: false))
        for state in [ClaspHrvFlow.State.liveCapture(remaining: 30), .stopping, .syncing(elapsed: 1), .analysing,
                      .result(result), .failed(.interrupted)] {
            XCTAssertNil(pick(.needsConnection, clasp: state), "\(state)")
        }
    }

    func testAnalysisFailuresAndRetry() {
        for failure in [ClaspHrvFlow.Failure.uncalibrated(.noReference), .refused(.tooLittleSignal), .storage] {
            var f = flow(analysing + [.failed(failure)])
            XCTAssertEqual(f.state, .failed(failure))
            XCTAssertEqual(f.handle(.start), [.startCapture])
        }
    }

    func testCancelAtEveryActiveStageSendsStop() {
        for events in [capturing, stopping, syncing, analysing, stopping + [.stopped(delivered: false)]] {
            var f = flow(events)
            XCTAssertEqual(f.handle(.cancel), [.sendStop], "\(f.state)")
            XCTAssertEqual(f.state, .idle)
        }
        for events in [[], analysing + [.analysed(result)], analysing + [.failed(.storage)]] {
            var f = flow(events)
            XCTAssertEqual(f.handle(.cancel), [])
            XCTAssertEqual(f.state, .idle)
        }
    }

    func testBackgroundingStopsARecordingButNotASync() {
        for events in [capturing, stopping] {
            var f = flow(events)
            XCTAssertEqual(f.handle(.backgrounded), [.sendStop])
            XCTAssertEqual(f.state, .failed(.interrupted))
        }
        var f = flow(syncing)
        XCTAssertEqual(f.handle(.backgrounded), [])
        XCTAssertEqual(f.state, .syncing(elapsed: 0))
    }

    func testStrayEventsChangeNothing() {
        var f = ClaspHrvFlow()
        for event in [ClaspHrvFlow.Event.recordsReady, .analysed(result), .stopped(delivered: true),
                      .tick(elapsed: 99, syncCompleted: true), .backgrounded] {
            XCTAssertEqual(f.handle(event), [])
            XCTAssertEqual(f.state, .idle)
        }
    }

    func testClaspOfferAndPreselection() {
        let all: [EcgHomeCardLogic.CaptureButton] = [.hidden, .enableOptIn, .enableTestCentre, .needsConnection, .capture]
        XCTAssertEqual(all.map(HrvReadingEntry.offersClasp), [false, false, true, true, true])
        XCTAssertEqual(all.map(HrvReadingEntry.preselectsClasp), [false, false, false, false, true])
    }

    func testOnlyTheHrvSurfaceCarriesACaptureButton() {
        XCTAssertTrue(HrvReadingEntry.hasCaptureButton(metricKey: "hrv"))
        for key in ["rhr", "recovery", "resp_rate", "vo2max_est"] {
            XCTAssertFalse(HrvReadingEntry.hasCaptureButton(metricKey: key), key)
        }
    }
}
