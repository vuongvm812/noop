import Foundation
import StrandAnalytics

// The ECG clasp HRV reading as a pure state machine: capture, stop, sync, analyse. It sends nothing itself;
// every transition returns the actions `ClaspHrvController` then performs. App-layer and Swift-only:
// Android has no capture entry outside Test Centre, so there is no Kotlin twin.

struct ClaspHrvFlow: Equatable {
    static let captureSeconds = 60
    /// Longest wait for the banked records before giving up.
    static let syncTimeoutSeconds = 120

    /// A reading computed from the banked records.
    struct Result: Equatable {
        let reading: EcgHrv.Reading
        /// Local day the capture started on.
        let day: String
    }

    enum Failure: Equatable {
        case cannotStart
        /// A capture this reading did not start may be running, so nothing is sent.
        case captureAlreadyRunning
        case interrupted
        case stopNotDelivered
        case syncTimedOut
        case noEcgStored
        case uncalibrated(EcgRateStatus)
        case refused(EcgHrv.Refusal)
        case storage
    }

    enum State: Equatable {
        case idle
        case liveCapture(remaining: Int)
        case stopping
        case syncing(elapsed: Int)
        case analysing
        case result(Result)
        case failed(Failure)
    }

    enum Event: Equatable {
        case start
        case startRefused
        case captureAlreadyRunning
        /// Whole seconds spent in the current stage. `recordsArrived`: some of this capture is stored.
        case tick(elapsed: Int, syncCompleted: Bool, recordsArrived: Bool = false)
        case stopped(delivered: Bool)
        case recordsReady
        case analysed(Result)
        case failed(Failure)
        case cancel
        case backgrounded
    }

    enum Effect: Equatable {
        case startCapture
        case sendStop
        case requestSync
        case analyse
    }

    private(set) var state: State = .idle

    var isActive: Bool {
        switch state {
        case .liveCapture, .stopping, .syncing, .analysing: return true
        case .idle, .result, .failed: return false
        }
    }

    /// Events that do not apply to the current state change nothing.
    mutating func handle(_ event: Event) -> [Effect] {
        switch (state, event) {
        case (.idle, .start), (.result, .start), (.failed, .start):
            state = .liveCapture(remaining: Self.captureSeconds)
            return [.startCapture]
        case (.liveCapture, .startRefused):
            state = .failed(.cannotStart)
            return []
        case (.liveCapture, .captureAlreadyRunning):
            state = .failed(.captureAlreadyRunning)
            return []
        case (.liveCapture, .tick(let elapsed, _, _)):
            let remaining = max(0, Self.captureSeconds - elapsed)
            if remaining > 0 {
                state = .liveCapture(remaining: remaining)
                return []
            }
            state = .stopping
            return [.sendStop]
        case (.stopping, .stopped(let delivered)):
            state = delivered ? .syncing(elapsed: 0) : .failed(.stopNotDelivered)
            return delivered ? [.requestSync] : []
        case (.syncing, .tick(let elapsed, let syncCompleted, let recordsArrived)):
            if elapsed < Self.syncTimeoutSeconds {
                state = .syncing(elapsed: elapsed)
            } else {
                state = .failed(syncCompleted && !recordsArrived ? .noEcgStored : .syncTimedOut)
            }
            return []
        case (.syncing, .recordsReady):
            state = .analysing
            return [.analyse]
        case (.analysing, .analysed(let result)):
            state = .result(result)
            return []
        case (.analysing, .failed(let failure)), (.syncing, .failed(let failure)):
            state = .failed(failure)
            return []
        case (.liveCapture, .backgrounded), (.stopping, .backgrounded):
            state = .failed(.interrupted)
            return [.sendStop]
        case (.liveCapture, .cancel), (.stopping, .cancel), (.syncing, .cancel), (.analysing, .cancel),
             (.failed(.stopNotDelivered), .cancel):
            state = .idle
            return [.sendStop]
        case (.result, .cancel), (.failed, .cancel):
            state = .idle
            return []
        default:
            return []
        }
    }
}

/// Which ways of taking a reading the sheet offers. Pure, so it can be tested without a view or a strap.
enum HrvReadingEntry {
    /// The clasp needs an attested MG and the Experimental opt-in; the other ECG gates only disable Start.
    static func offersClasp(_ button: EcgHomeCardLogic.CaptureButton) -> Bool {
        switch button {
        case .capture, .needsConnection, .enableTestCentre: return true
        case .hidden, .enableOptIn: return false
        }
    }

    /// Clasp is preselected only when it can start now.
    static func preselectsClasp(_ button: EcgHomeCardLogic.CaptureButton) -> Bool { button == .capture }

    /// The source to preselect, or nil to keep the current one: once the user has picked or either reading
    /// has left idle, a gate that drops must not swap the screen away from it.
    static func preselection(_ button: EcgHomeCardLogic.CaptureButton, userChose: Bool, wristIdle: Bool,
                             clasp: ClaspHrvFlow.State) -> Bool? {
        guard !userChose, wristIdle, clasp == .idle else { return nil }
        return preselectsClasp(button)
    }

    /// The Today key metrics, cards and cells that carry a capture button.
    static func hasCaptureButton(metricKey: String) -> Bool { metricKey == "hrv" }
}
