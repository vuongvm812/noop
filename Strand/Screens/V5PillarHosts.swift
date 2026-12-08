import SwiftUI
import Foundation
import StrandDesign
import StrandAnalytics
import WhoopStore
import WhoopProtocol

// V5PillarHosts.swift — the thin Wave-3 host wrappers that feed the two PURE v5 pillar screens
// (FusedRecordView + RhythmView) the engine results they take by init. The views own only
// presentation and previews from a fixture; these hosts do the I/O — they load the rows the store
// already holds, run the pure engine, and hand the result down. Self-contained: each takes the
// Repository / AppModel via the environment, exactly like every other screen.
//
// Mounted as reachable nav destinations by RootView (macOS sidebar) + RootTabView (iOS More list)
// and reachable via NavRouter deep-links from the Health / Devices&Sources hubs.

// MARK: - Fused record host ("Your Data, Fused")

/// Loads today's fused record via `AppModel.buildTodayFusedRecord()` (the additive multi-device
/// adapter) and feeds `FusedRecordView`. Re-loads when fresh data lands (`repo.refreshSeq`).
struct FusedRecordHost: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var repo: Repository

    @State private var record = FusedRecord(rows: [], dayOwner: nil, contributingSourceCount: 0)
    @State private var loaded = false

    var body: some View {
        Group {
            if loaded {
                FusedRecordView(record: record)
            } else {
                ScreenScaffold(title: "Your Data, Fused",
                               subtitle: "Building your best-sourced record…") {
                    ComingSoon(what: "Reading your sources…", symbol: "square.stack.3d.up")
                }
            }
        }
        .task(id: repo.refreshSeq) {
            record = await model.buildTodayFusedRecord()
            loaded = true
        }
    }
}

// MARK: - Rhythm host (experimental beat-to-beat visualization)

/// Loads the most recent banked night's R-R windows, runs the pure `RhythmScreener` over each
/// still, resting window, and feeds `RhythmView` (which self-gates on its own consent before it
/// shows anything). All math is on-device; nothing is computed until the user passes the gate.
struct RhythmHost: View {
    @EnvironmentObject private var repo: Repository
    /// Optional dismissal hook when presented as a sheet (iOS / drill-in).
    var onClose: (() -> Void)? = nil

    @AppStorage(RhythmConsent.acceptedVersionKey) private var acceptedVersion = ""
    @AppStorage(RhythmConsent.enabledKey) private var enabled = false

    @State private var night: RhythmScreener.NightRhythmSummary?
    @State private var windows: [RhythmScreener.WindowResult] = []
    /// #1360: why the night is empty, so the empty state reads truthfully. `.gatheringData` until `load`
    /// diagnoses it (or when there simply isn't enough data yet — the honest "try again" default).
    @State private var emptyReason: RhythmEmptyState = .gatheringData
    @State private var loaded = false

    private var consentGiven: Bool { RhythmConsent.isGiven(enabled: enabled, acceptedVersion: acceptedVersion) }

    var body: some View {
        RhythmView(night: night, windows: windows, emptyReason: emptyReason, onClose: onClose)
            // Only compute once consent is given (the view shows the gate otherwise) AND on fresh data.
            .task(id: "\(consentGiven)|\(repo.refreshSeq)") {
                guard consentGiven, !loaded else { return }
                if let result = await RhythmNight.load(repo) {
                    windows = result.windows
                    night = result.summary
                    emptyReason = result.emptyReason
                }
                loaded = true
            }
    }
}

/// The most recent banked night screened for rhythm. The Rhythm screen and the Today Rhythm card both
/// read through this, so the two cannot describe the same night differently.
struct RhythmNight {
    let endTs: Int
    let windows: [RhythmScreener.WindowResult]
    let summary: RhythmScreener.NightRhythmSummary
    let emptyReason: RhythmEmptyState

    /// The last screened night, so an unchanged night is not re-read on every refresh or re-appear.
    @MainActor private static var cached: (key: String, night: RhythmNight)?

    /// The night's bounds plus a row-free fingerprint of its raw rows under every id the reads union, so a
    /// late backfill or a strap switch misses the cache. Nil (never cache) when it cannot be computed.
    @MainActor
    private static func cacheKey(_ repo: Repository, from lo: Int, to hi: Int) async -> String? {
        guard let store = await repo.storeHandle(),
              let paired = try? DeviceRegistryStore(dbQueue: store.registryWriter).all() else { return nil }
        let ids = Repository.rawWhoopSourceIds(
            activeDeviceId: repo.deviceId,
            registeredWhoopIds: paired.filter { $0.brand.caseInsensitiveCompare("WHOOP") == .orderedSame }.map(\.id))
        var key = "\(lo)|\(hi)"
        for id in ids {
            guard let rows = try? await store.dayStreamFingerprint(deviceId: id, from: lo, to: hi) else { return nil }
            key += "|\(id)=\(rows)"
        }
        return key
    }

    /// Read the most recent banked sleep session, pull its R-R + gravity, split into ~5-minute windows,
    /// gate each on stillness + resting rate, and screen it. Descriptive stats only — never a verdict.
    /// Nil when there is no session or no R-R. Callers check consent first.
    @MainActor
    static func load(_ repo: Repository) async -> RhythmNight? {
        guard let lastSleep = (await repo.allSleepSessions(days: 14)).last else { return nil }
        let lo = lastSleep.effectiveStartTs
        let hi = lastSleep.endTs
        guard hi > lo else { return nil }
        // Taken before the reads: rows landing mid-read leave a stale key, which only costs a re-read.
        let key = await cacheKey(repo, from: lo, to: hi)
        if let key, let cached, cached.key == key { return cached.night }
        // The selected night can belong to a previous/archived strap. Resolve the same all-WHOOP worn
        // timeline used by Sleep rather than pinning its raw physiology to whichever strap is active now.
        let rrRows = await repo.rrIntervals(from: lo, to: hi, limit: 200_000)
        guard !rrRows.isEmpty else { return nil }
        let grav = await repo.gravitySamplesUnion(from: lo, to: hi, limit: 200_000)
        let night = await Task.detached(priority: .userInitiated) {
            screen(from: lo, to: hi, rr: rrRows, gravity: grav)
        }.value
        if let key { cached = (key, night) }
        return night
    }

    private static func screen(from lo: Int, to hi: Int,
                               rr rrRows: [RRInterval], gravity grav: [GravitySample]) -> RhythmNight {
        // Window the night into 5-minute slices; a slice is "still" when its gravity variance is small.
        let windowSec = 5 * 60
        var results: [RhythmScreener.WindowResult] = []
        var t = lo
        while t < hi {
            let wEnd = min(t + windowSec, hi)
            let wRR = rrRows.filter { $0.ts >= t && $0.ts < wEnd }
            if wRR.count >= RhythmScreener.windowMinBeats {
                let wGrav = grav.filter { $0.ts >= t && $0.ts < wEnd }
                let still = isStill(wGrav)
                let input = RhythmScreener.WindowInput(rr: wRR, motionStill: still)
                results.append(RhythmScreener.screenWindow(input))
            }
            t = wEnd
        }
        // #1360: diagnose an empty night honestly. `hadMotionSignal` = the strap wrote ANY gravity sample
        // (a ring writes none, #804); `beatsAreBanked` is measured over the whole night's stored R-R from
        // the record timestamps (never the interval values), so it also detects the banked-capture class.
        let reason = RhythmScreener.classifyEmptyState(
            windows: results,
            hadMotionSignal: !grav.isEmpty,
            beatsAreBanked: RhythmScreener.nightBeatsAreBanked(
                rrMs: rrRows.map { Double($0.rrMs) }, tsSec: rrRows.map { $0.ts }))
        return RhythmNight(endTs: hi, windows: results,
                           summary: RhythmScreener.summarizeNight(results), emptyReason: reason)
    }

    /// A window is "still" when its accelerometer magnitude varies little (a resting wrist). A coarse,
    /// conservative gate — movement is the single biggest false signal for a regularity read, so we err
    /// toward NOT reading a window rather than describing a moving one.
    private static func isStill(_ grav: [GravitySample]) -> Bool {
        guard grav.count >= 4 else { return false }
        let mags = grav.map { ($0.x * $0.x + $0.y * $0.y + $0.z * $0.z).squareRoot() }
        let mean = mags.reduce(0, +) / Double(mags.count)
        guard mean > 0 else { return false }
        let variance = mags.map { ($0 - mean) * ($0 - mean) }.reduce(0, +) / Double(mags.count)
        // Normalised standard deviation below ~3% of the mean magnitude reads as a still wrist.
        return (variance.squareRoot() / mean) < 0.03
    }
}
