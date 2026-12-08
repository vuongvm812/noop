import Foundation
import StrandAnalytics
import WhoopProtocol

/// The ECG capture in progress: the live R17 records held in memory only, and what they show so far.
///
/// Its own observable rather than part of `LiveState`, so only the views showing a capture redraw.
/// Nothing here is persisted; the banked R16 records are the capture of record.
@MainActor
final class EcgLiveMonitor: ObservableObject {
    /// About two minutes of records; a capture window is shorter.
    static let maxRecords = 120

    @Published private(set) var isCapturing = false
    /// Whole seconds since the capture was started.
    @Published private(set) var elapsed = 0
    @Published private(set) var snapshot = EcgLiveSnapshot.empty

    private var records: [EcgRecord] = []
    private var startedAt = Date()
    private var timer: Timer?
    /// Advances with every buffer change, so a late result for an older buffer is dropped.
    private var generation = 0

    var recordCount: Int { records.count }

    func start() {
        generation += 1
        timer?.invalidate()
        records = []
        snapshot = .empty
        elapsed = 0
        startedAt = Date()
        isCapturing = true
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isCapturing else { return }
                self.elapsed = Int(Date().timeIntervalSince(self.startedAt))
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func ingest(_ packet: LabradorR17) {
        guard isCapturing else { return }
        let record = EcgRecord(packet)
        // A re-sent frame must not count twice.
        if let last = records.last, last.sequence == record.sequence, last.time == record.time { return }
        records.append(record)
        if records.count > EcgLiveMonitor.maxRecords {
            records.removeFirst(records.count - EcgLiveMonitor.maxRecords)
        }
        generation += 1
        let buffer = records
        let current = generation
        Task.detached(priority: .userInitiated) { [weak self] in
            let next = EcgLiveSnapshot.of(buffer)
            await self?.publish(next, generation: current)
        }
    }

    private func publish(_ next: EcgLiveSnapshot, generation: Int) {
        guard isCapturing, generation == self.generation else { return }
        snapshot = next
    }

    func stop() {
        generation += 1
        timer?.invalidate()
        timer = nil
        isCapturing = false
    }
}
