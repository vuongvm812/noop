import Foundation

/// When the post-offload dashboard refresh and re-score may start.
enum PostOffloadRefreshPolicy {
    /// The longest a refresh waits for a busy offload, so a strap that keeps re-kicking sessions cannot
    /// starve it.
    static let maxDeferSeconds: TimeInterval = 15 * 60

    static func shouldRun(backfilling: Bool, continuationPending: Bool, waitedSeconds: TimeInterval,
                          maxDeferSeconds: TimeInterval = maxDeferSeconds) -> Bool {
        (!backfilling && !continuationPending) || waitedSeconds >= maxDeferSeconds
    }
}
