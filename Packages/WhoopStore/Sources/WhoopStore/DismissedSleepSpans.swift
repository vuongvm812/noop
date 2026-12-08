import Foundation

/// The pure logic behind a DELETED sleep night's durable tombstone (#65/#68).
///
/// Deleting a DETECTED sleep must suppress its re-detection so the night does not silently come back
/// on the next analyze pass, WITH an undo. The tombstones are rows of the `dismissedSleep` table
/// (`UserDataStore`), read as `"startTs:endTs"` tokens. This enum owns what is pure about them, in
/// lockstep with the Kotlin read/guard semantics (`com.noop.data.DismissedSleepGuard`).
public enum DismissedSleepSpans {

    /// Parse a token list into `(start, end)` windows for the engine's re-detection guard.
    /// Malformed / non-positive-width entries are dropped so a corrupt value can never hide everything
    /// (mirrors `WorkoutSource`'s parser). Order is preserved.
    public static func windows(from tokens: [String]) -> [(start: Int, end: Int)] {
        tokens.compactMap { s in
            let parts = s.split(separator: ":")
            guard parts.count == 2, let a = Int(parts[0]), let b = Int(parts[1]), b > a else { return nil }
            return (a, b)
        }
    }
    /// True when `[sessionStart, sessionEnd)` time-overlaps ANY dismissed window: the engine's
    /// re-detection guard predicate. Overlap (not exact startTs) because a re-detected onset drifts as
    /// more raw data arrives. Uses the same half-open `<` test the engine and the Android twin use.
    public static func isSuppressed(sessionStart: Int, sessionEnd: Int,
                                    windows: [(start: Int, end: Int)]) -> Bool {
        windows.contains { sessionStart < $0.end && $0.start < sessionEnd }
    }

    /// Whether deleting a night writes a suppression tombstone (#65). A DETECTED night is tombstoned so
    /// the recompute does not regenerate it. A user-created/edited (`userEdited`) night (a hand-corrected
    /// night or a manually-added nap) is deleted WITHOUT a tombstone: it is never re-detected, so
    /// suppressing its window would needlessly block a real future night overlapping it. (Android twin:
    /// `DismissedSleepGuard.writesTombstoneOnDelete`.)
    public static func writesTombstoneOnDelete(userEdited: Bool) -> Bool { !userEdited }
}
