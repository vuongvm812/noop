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
