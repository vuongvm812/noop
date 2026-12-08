import Foundation
import StrandAnalytics
import WhoopStore

/// What the clasp reading needs from the app. A seam, so the whole flow runs in tests with no strap.
@MainActor
protocol ClaspHrvStrap: AnyObject {
    var deviceId: String { get }
    /// Connected and bonded, so a sync or a stop can reach the strap.
    var canReach: Bool { get }
    var isSyncing: Bool { get }
    /// Unix time the last history sync completed.
    var lastSyncedAt: TimeInterval? { get }
    var captureMayBeRunning: Bool { get }
    /// False when the start was not sent.
    func startCapture() -> Bool
    /// False when the stop was not sent.
    func stopCapture() -> Bool
    /// Keep trying to deliver the stop, beyond the life of this reading's screen.
    func stopWhenReachable()
    func requestSync()
    func store() async -> WhoopStore?
    func savedReading() async
}

/// Runs `ClaspHrvFlow`: starts and stops the capture, asks for the existing manual-tier sync, waits for the
/// banked R16 records, and computes HRV from them. No BLE command of its own.
@MainActor
final class ClaspHrvController: ObservableObject {
    /// Record clocks are not the phone's clock; this much slack before the start and after the stop.
    static let leadSlack = 5
    static let tailSlack = 10
    private static let resyncSeconds = 10.0

    @Published private(set) var flow = ClaspHrvFlow()
    @Published private(set) var saved = false

    private let now: () -> Date
    private var strap: ClaspHrvStrap?
    private var stageStart = Date()
    private var startedAt = Date()
    private var stoppedAt = Date()
    private var syncRequestedAt = Date()
    private var lastKickAt = Date()
    private var lastCount = 0
    private var quietPolls = 0
    private var resentStop = false
    /// Advances on every new run and cancel, so work awaiting the store cannot land on a later run.
    private var generation = 0
    private var ticker: Task<Void, Never>?
    private var polling = false

    init(now: @escaping () -> Date = Date.init) {
        self.now = now
    }

    deinit { ticker?.cancel() }

    var state: ClaspHrvFlow.State { flow.state }

    func start(_ strap: ClaspHrvStrap, ticks: Bool = true) {
        guard !flow.isActive else { return }
        self.strap = strap
        generation += 1
        saved = false
        send(.start)
        ticker?.cancel()
        guard ticks else { return }
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                await self?.tick()
            }
        }
    }

    func cancel() {
        generation += 1
        ticker?.cancel()
        ticker = nil
        send(.cancel)
    }

    func backgrounded() { send(.backgrounded) }

    /// One second's work. The timer calls it; tests call it directly.
    func tick() async {
        guard let strap else { return }
        switch flow.state {
        case .liveCapture:
            send(.tick(elapsed: Int(now().timeIntervalSince(stageStart)), syncCompleted: false))
        case .syncing:
            await pollSync(strap)
        case .idle, .stopping, .analysing, .result, .failed:
            break
        }
    }

    private func send(_ event: ClaspHrvFlow.Event) {
        for effect in flow.handle(event) { perform(effect) }
    }

    private func perform(_ effect: ClaspHrvFlow.Effect) {
        guard let strap else { return }
        switch effect {
        case .startCapture:
            startedAt = now()
            stageStart = startedAt
            resentStop = false
            if strap.captureMayBeRunning {
                send(.captureAlreadyRunning)
            } else if !strap.startCapture() {
                send(.startRefused)
            }
        case .sendStop:
            let delivered = stopOwnCapture(strap)
            stoppedAt = now()
            send(.stopped(delivered: delivered))
        case .requestSync:
            stageStart = now()
            syncRequestedAt = stageStart
            lastKickAt = stageStart
            lastCount = 0
            quietPolls = 0
            strap.requestSync()
        case .analyse:
            let run = generation
            Task { await self.analyse(strap, run: run) }
        }
    }

    private func stopOwnCapture(_ strap: ClaspHrvStrap) -> Bool {
        let delivered = strap.stopCapture()
        if !delivered { strap.stopWhenReachable() }
        return delivered
    }

    private func pollSync(_ strap: ClaspHrvStrap) async {
        guard !polling else { return }
        polling = true
        defer { polling = false }
        let run = generation
        let elapsed = Int(now().timeIntervalSince(stageStart))
        let completed = (strap.lastSyncedAt ?? 0) >= syncRequestedAt.timeIntervalSince1970
        let store = await strap.store()
        let from = Int(startedAt.timeIntervalSince1970) - Self.leadSlack
        let end = Int(stoppedAt.timeIntervalSince1970)
        let banked = ((try? await store?.ecgRecordTimestamps(deviceId: strap.deviceId)) ?? []).filter { $0 >= from }
        guard run == generation, case .syncing = flow.state else { return }

        // A record well after the stop means the strap is still recording.
        if let latest = banked.last, latest > end + 2 * Self.tailSlack, !resentStop {
            resentStop = stopOwnCapture(strap)
        }
        let count = banked.filter { $0 <= end + Self.tailSlack }.count
        quietPolls = !strap.isSyncing && count > 0 && count == lastCount ? quietPolls + 1 : 0
        lastCount = count
        let reachedTheStop = (banked.last ?? 0) >= end - 3
        // Readiness comes before the timeout: a suspended app may wake past it with the records stored.
        let timedOut = elapsed >= ClaspHrvFlow.syncTimeoutSeconds
        if count > 0 && ((reachedTheStop && (quietPolls >= 1 || timedOut))
                         || (completed && (quietPolls >= 3 || timedOut))) {
            send(.recordsReady)
            return
        }
        send(.tick(elapsed: elapsed, syncCompleted: completed, recordsArrived: count > 0))
        guard case .syncing = flow.state else { return }
        if !strap.isSyncing && strap.canReach && now().timeIntervalSince(lastKickAt) >= Self.resyncSeconds {
            lastKickAt = now()
            strap.requestSync()
        }
    }

    private func analyse(_ strap: ClaspHrvStrap, run: Int) async {
        let event = await analysis(strap)
        guard run == generation else { return }
        send(event)
    }

    private func analysis(_ strap: ClaspHrvStrap) async -> ClaspHrvFlow.Event {
        guard let store = await strap.store() else { return .failed(.storage) }
        let deviceId = strap.deviceId
        let from = Int(startedAt.timeIntervalSince1970) - Self.leadSlack
        let to = Int(stoppedAt.timeIntervalSince1970) + Self.tailSlack
        do {
            try await EcgCaptureAnalyzer.refresh(store: store, deviceId: deviceId,
                                                 now: Int(now().timeIntervalSince1970))
            let rows = try await store.ecgCaptures(deviceId: deviceId, limit: 20)
            // The row that shares most of this run's window lends its calibration; a longer, earlier
            // capture that only touches the window must not win.
            func overlap(_ row: EcgCaptureRow) -> Int { min(row.endTs, to) - max(row.startTs, from) }
            guard let template = rows.filter({ overlap($0) >= 0 })
                .max(by: { overlap($0) < overlap($1) }) else { return .failed(.noEcgStored) }
            // Exactly the records of this run's window, whatever the stored row spans.
            var window = template
            window.startTs = from
            window.endTs = to
            guard let analysis = try await EcgCaptureAnalyzer.load(store: store, capture: window) else {
                return .failed(.noEcgStored)
            }
            guard analysis.calibration.isCalibrated else {
                return .failed(.uncalibrated(analysis.calibration.status))
            }
            switch EcgHrv.compute(analysis) {
            case .refused(let reason):
                return .failed(.refused(reason))
            case .reading(let reading):
                return .analysed(ClaspHrvFlow.Result(reading: reading, day: Repository.dayString(startedAt)))
            }
        } catch {
            return .failed(.storage)
        }
    }

    /// Bank the RMSSD under the clasp source. The capture row's HRV columns were written by the capture pass
    /// and describe the stored capture as a whole, which need not equal this reading's window.
    func save() async {
        guard case .result(let result) = flow.state, !saved, let strap else { return }
        saved = true
        guard let store = await strap.store() else {
            saved = false
            return
        }
        do {
            try await store.upsertMetricSeries(
                [MetricPoint(day: result.day, key: HRVSnapshot.metricKey, value: result.reading.rmssd)],
                deviceId: HRVSnapshot.ecgSourceId)
            await strap.savedReading()
        } catch {
            saved = false
        }
    }
}

/// Delivers a stop that could not be sent: one task that tries every few seconds while a capture may be
/// running, and ends once it no longer is. `AppModel` holds it, so closing the reading does not end it.
@MainActor
final class ClaspHrvStopRetry {
    private let interval: TimeInterval
    private var task: Task<Void, Never>?

    init(interval: TimeInterval = 5) {
        self.interval = interval
    }

    func begin(mayBeRunning: @escaping @MainActor () -> Bool, canReach: @escaping @MainActor () -> Bool,
               stop: @escaping @MainActor () -> Void) {
        task?.cancel()
        let nanoseconds = UInt64(interval * 1_000_000_000)
        task = Task { @MainActor in
            while !Task.isCancelled && mayBeRunning() {
                if canReach() { stop() }
                try? await Task.sleep(nanoseconds: nanoseconds)
            }
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
    }
}

/// The app behind the seam.
@MainActor
final class ClaspHrvAppStrap: ClaspHrvStrap {
    private let model: AppModel

    init(_ model: AppModel) {
        self.model = model
    }

    var deviceId: String { model.repo.deviceId }
    var canReach: Bool { model.live.connected && model.live.bonded }
    var isSyncing: Bool { model.live.backfilling }
    var lastSyncedAt: TimeInterval? { model.live.lastSyncedAt }
    var captureMayBeRunning: Bool { model.ecgMayBeRunning }
    func startCapture() -> Bool { model.ecgStartCapture(reportsResult: false) }
    func stopCapture() -> Bool { model.ecgStopCapture(reportsResult: false) }
    func stopWhenReachable() { model.ecgStopWhenReachable() }
    func requestSync() { model.ble.syncNow() }
    func store() async -> WhoopStore? { await model.repo.storeHandle() }
    func savedReading() async { await model.repo.refresh() }
}
