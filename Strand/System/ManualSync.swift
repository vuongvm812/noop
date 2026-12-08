import Foundation

/// The pure rules of a user-pressed Sync: which jobs it starts, and when the forced recompute that follows
/// them is due. `AppModel.syncActiveDevice()` is the one entry point that reads these. App-layer and
/// Swift-only, so there is no Kotlin twin.
enum ManualSync {

    /// One thing a manual sync starts before it recomputes.
    enum Job: Equatable {
        /// The active device's own history sync (a ring has none to request, so it is reconnected).
        case device(TodayRefreshSource)
        /// A one-off history sync of a Garmin watch that is paired but not the active device.
        case inactiveGarminWatch
        /// The Apple Health import the app otherwise runs on foreground entry.
        case appleHealthImport
        /// The signed-in Garmin Connect pull.
        case garminCloud
    }

    static func jobs(source: TodayRefreshSource, hasInactiveGarminWatch: Bool,
                     canImportAppleHealth: Bool,
                     canPullGarminCloud: Bool = false) -> [Job] {
        var jobs: [Job] = []
        switch source {
        case .whoop, .garmin, .oura: jobs.append(.device(source))
        case .huawei, .none: break
        }
        if hasInactiveGarminWatch { jobs.append(.inactiveGarminWatch) }
        if canImportAppleHealth { jobs.append(.appleHealthImport) }
        if canPullGarminCloud { jobs.append(.garminCloud) }
        return jobs
    }

    /// Why the recompute is due.
    enum Due: Equatable {
        /// Nothing the sync started is running any more. This covers every way an offload ends, and a
        /// request that was declined: none of them has to be told apart, because all of them recompute.
        case quiet
        /// Something still reported itself running at the bound.
        case timedOut
    }

    /// Where the running manual sync is when another one is asked for.
    enum Phase: Equatable { case idle, awaitingJobs, recomputing }

    /// What a request for a Sync is given.
    enum Admission: Equatable {
        /// Nothing was in flight: a new round starts.
        case start
        /// The round in flight, or the follow-up already queued, answers this request.
        case covered
        /// The recompute is already reading the store, so one more round follows it.
        case followUp
    }

    static func admit(_ phase: Phase, followUpQueued: Bool) -> Admission {
        switch phase {
        case .idle: return .start
        case .awaitingJobs: return .covered
        case .recomputing: return followUpQueued ? .covered : .followUp
        }
    }

    /// The strap-log line for a request that started no round.
    static func admissionLine(_ admission: Admission, phase: Phase) -> String? {
        switch admission {
        case .start: return nil
        case .followUp: return "Sync: manual — recompute running; one more round follows it"
        case .covered:
            return phase == .awaitingJobs
                ? "Sync: manual — already in flight; its recompute covers this request"
                : "Sync: manual — a follow-up round is already queued"
        }
    }

    /// The least a spinner shows once its request is taken, and the longest it waits for that.
    static let minSpinSeconds: TimeInterval = 1
    static let maxSpinSeconds: TimeInterval = 5

    /// Whether the pull or Refresh spinner may go. The recompute carries on behind it and publishes by
    /// itself. `requestTaken`: the device's sync was seen to start or to be running, or a request folded
    /// into a round in flight had no device to ask.
    static func spinnerReleaseDue(requestTaken: Bool, roundFinished: Bool, elapsed: TimeInterval) -> Bool {
        roundFinished || elapsed >= maxSpinSeconds || (requestTaken && elapsed >= minSpinSeconds)
    }

    /// How long every job must stay idle before it counts as finished. An offload that auto-continues drops
    /// `backfilling` between passes, and a Garmin or Oura request takes a moment to report itself busy.
    static let quietSeconds: TimeInterval = 3
    /// The longest a Sync waits before recomputing anyway. A longer offload still re-scores when it
    /// completes, through the ordinary post-offload path.
    static let timeoutSeconds: TimeInterval = 300
    static let pollSeconds: TimeInterval = 0.5

    /// Fed one observation per poll; answers once the recompute is due.
    struct Waiter {
        private var quietSince: TimeInterval?

        /// `elapsed` is seconds since the jobs were started.
        mutating func observe(busy: Bool, elapsed: TimeInterval) -> Due? {
            if busy {
                quietSince = nil
            } else {
                let since = quietSince ?? elapsed
                quietSince = since
                if elapsed - since >= ManualSync.quietSeconds { return .quiet }
            }
            return elapsed >= ManualSync.timeoutSeconds ? .timedOut : nil
        }
    }

    /// How long one job of a round took.
    enum Span: Equatable {
        /// The round did not start it.
        case notRun
        /// Still running when the line was written.
        case running
        case took(milliseconds: Int)

        static func since(_ start: DispatchTime) -> Span {
            .took(milliseconds: Int((DispatchTime.now().uptimeNanoseconds &- start.uptimeNanoseconds) / 1_000_000))
        }

        fileprivate var text: String {
            switch self {
            case .notRun: return "-"
            case .running: return "running"
            case .took(let ms): return "\(ms)ms"
            }
        }
    }

    /// Where one manual sync round spent its time: the jobs it waited on, which overlap, then the phases that
    /// followed them one after another. `offload` is the active device's own sync.
    struct Timings: Equatable {
        var offload = Span.notRun
        var healthImport = Span.notRun
        var garminCloud = Span.notRun
        var garminWatch = Span.notRun
        var wait = Span.notRun
        var recompute = Span.notRun
        var race = Span.notRun
        var publish = Span.notRun
        var writeBack = Span.notRun
        var total = Span.notRun
    }

    /// The one strap-log line a round ends with. Durations only.
    static func timingLine(_ t: Timings) -> String {
        let fields: [(String, Span)] = [
            ("offload", t.offload), ("healthImport", t.healthImport), ("garminCloud", t.garminCloud),
            ("garminWatch", t.garminWatch), ("wait", t.wait), ("recompute", t.recompute), ("race", t.race),
            ("publish", t.publish), ("writeBack", t.writeBack), ("total", t.total),
        ]
        return "Sync: manual timing " + fields.map { "\($0.0)=\($0.1.text)" }.joined(separator: " ")
    }

    /// The strap-log line for the kick. `started` holds only jobs observed to start; a job that was already
    /// running, or a WHOOP request parked for the connect handshake, is said as such.
    static func kickLine(started: [Job], alreadyRunning: [Job] = [], waitingForStrap: Bool = false) -> String {
        var parts: [String] = []
        if !started.isEmpty { parts.append("kicked " + names(started)) }
        if !alreadyRunning.isEmpty { parts.append("already running: " + names(alreadyRunning)) }
        if waitingForStrap { parts.append("WHOOP sync request is waiting for the strap") }
        if parts.isEmpty { parts.append("no device sync or import could be started") }
        return "Sync: manual — " + parts.joined(separator: "; ")
    }

    private static func names(_ jobs: [Job]) -> String {
        jobs.map { job -> String in
            switch job {
            case .device(.whoop): return "WHOOP"
            case .device(.garmin): return "Garmin watch"
            case .device(.oura): return "Oura ring"
            case .device: return "device"
            case .inactiveGarminWatch: return "Garmin watch (not active)"
            case .appleHealthImport: return "Apple Health import"
            case .garminCloud: return "Garmin Connect"
            }
        }.joined(separator: ", ")
    }
}
