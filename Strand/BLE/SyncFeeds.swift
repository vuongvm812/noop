import Foundation
import SwiftUI

// The two things that change on every offload chunk, each on its own `ObservableObject`.
//
// `LiveState` is observed by most of the app, and an `ObservableObject` invalidates EVERY observer on ANY
// published change, so a chunk counter or a log tick published there re-evaluated the Today header, the
// live heart-rate card and the battery rows for each chunk of a sync. Only the views that draw a chunk
// count or the log observe these.

/// Publish at once after a quiet window, otherwise once at its end, however often asked. The policy is
/// `LiveState.logPublishDecision`.
@MainActor
final class CoalescedPublisher {
    private var lastPublish: Double = -.greatestFiniteMagnitude
    private var flushQueued = false

    func request(_ publish: @escaping @MainActor () -> Void) {
        let now = ProcessInfo.processInfo.systemUptime
        switch LiveState.logPublishDecision(now: now, lastPublish: lastPublish, flushQueued: flushQueued) {
        case .alreadyQueued:
            return
        case .publishNow:
            lastPublish = now
            publish()
        case .scheduleIn(let wait):
            flushQueued = true
            Task { @MainActor [weak self] in
                // `try?` and NOT an early return on failure: the flag suppresses every other publish in the
                // window, so the one thing this closure must always do is clear it (#2547).
                try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                guard let self else { return }
                self.flushQueued = false
                self.lastPublish = ProcessInfo.processInfo.systemUptime
                publish()
            }
        }
    }
}

/// The offload session's chunk tallies. `counts` is exact and is what logs and the session verdict read;
/// `shown` is the copy views draw, published at most four times a second so that every readout of the
/// count states the same number.
@MainActor
final class SyncProgress: ObservableObject {
    struct Counts: Equatable {
        /// Chunks acked this session: a count, never a percent, because the total is unknowable.
        var chunks = 0
        /// Chunks that decoded sensor rows, and chunks that held only the strap's console output.
        var decoded = 0
        var console = 0
    }

    private(set) var counts = Counts()
    @Published private(set) var shown = Counts()
    private let publisher = CoalescedPublisher()

    func update(_ change: (inout Counts) -> Void) {
        change(&counts)
        publisher.request { [weak self] in self?.flush() }
    }

    /// A session boundary: published at once, so a new session never shows the last one's count.
    func reset() {
        counts = Counts()
        flush()
    }

    func flush() {
        if shown != counts { shown = counts }
    }
}

/// What the Live screen's log card draws: a bounded copy of the newest lines.
///
/// A copy and not a slice of the buffer, so holding it does not make the next `append(log:)` duplicate all
/// of `LiveState`'s lines.
@MainActor
final class LogFeed: ObservableObject {
    /// How many trailing lines are copied out and rendered. The buffer keeps `LiveState.maxLogLines`, and
    /// Copy / Save / the export read all of it (#2521).
    nonisolated static let tailLines = 200

    struct Snapshot {
        /// Ticks once per publish.
        var revision: UInt64 = 0
        /// The number of `lines.first` among every line ever appended, which makes `ids` stable row
        /// identities across both appends and trims.
        var firstID = 0
        var lines: [String] = []
        var ids: Range<Int> { firstID..<(firstID + lines.count) }
        func line(_ id: Int) -> String { lines[id - firstID] }
    }

    @Published private(set) var snapshot = Snapshot()
    private let publisher = CoalescedPublisher()
    private var appended = 0

    /// One line was appended to the buffer. `buffer` is read at publish time, not per line.
    func noteAppend(buffer: @escaping @MainActor () -> [String]) {
        appended += 1
        publisher.request { [weak self] in
            guard let self else { return }
            let lines = Array(LiveState.renderedTail(buffer(), tailLines: Self.tailLines))
            self.snapshot = Snapshot(revision: self.snapshot.revision &+ 1,
                                     firstID: self.appended - lines.count, lines: lines)
        }
    }
}

/// Observe one object for just this part of a view, so its changes re-evaluate only what is inside.
struct Observing<Object: ObservableObject, Content: View>: View {
    @ObservedObject private var object: Object
    private let content: (Object) -> Content

    init(_ object: Object, @ViewBuilder content: @escaping (Object) -> Content) {
        self.object = object
        self.content = content
    }

    var body: some View { content(object) }
}
