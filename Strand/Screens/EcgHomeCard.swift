import SwiftUI
import StrandDesign
import StrandAnalytics
import WhoopStore

// The Today "Rhythm & ECG" card: last night's experimental rhythm picture, the MG-only entry into the
// existing ECG probe, and the last banked ECG reading. It adds no BLE command and no gate of its own
// beyond the ones the Devices screen applies.

/// The card's visibility rules, pure so they can be tested without a view or a strap.
enum EcgHomeCardLogic {
    /// What the capture control offers. Anything but `.capture` only routes or explains.
    enum CaptureButton: Equatable {
        case hidden
        case enableOptIn
        case enableTestCentre
        case needsConnection
        case capture
    }

    /// Same gates as the Devices ECG menu entry. `mayBeRunning` keeps Stop reachable after the opt-in is
    /// switched off mid-capture.
    static func captureButton(isActiveWhoop: Bool, isMG: Bool, optIn: Bool, mayBeRunning: Bool,
                              testCentre: Bool, connected: Bool, encryptedBond: Bool) -> CaptureButton {
        guard isActiveWhoop, isMG else { return .hidden }
        guard optIn || mayBeRunning else { return .enableOptIn }
        guard testCentre else { return .enableTestCentre }
        guard connected, encryptedBond else { return .needsConnection }
        return .capture
    }
}

struct EcgHomeCard: View {
    var surfaceOpacity: Double = 1

    // Deliberately no AppModel / LiveState here: both publish ~1 Hz, and only the capture control needs
    // them, so that leaf observes them on its own.
    @EnvironmentObject private var repo: Repository
    @EnvironmentObject private var router: NavRouter

    @AppStorage(RhythmConsent.acceptedVersionKey) private var acceptedVersion = ""
    @AppStorage(RhythmConsent.enabledKey) private var rhythmEnabled = false

    @State private var night: RhythmNight?
    @State private var lastCapture: EcgCaptureSummary?
    @State private var lastRhythm: String?
    @AppStorage(EcgRhythmConsent.acceptedVersionKey) private var ecgRhythmVersion = ""
    @State private var loaded = false
    @State private var probeDismissals = 0
    @State private var captureChanges = 0
    @State private var showCaptures = false

    private var consentGiven: Bool {
        RhythmConsent.isGiven(enabled: rhythmEnabled, acceptedVersion: acceptedVersion)
    }

    var body: some View {
        // No outer spacing: the capture control is mounted even when it shows nothing, and pads itself.
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: NoopMetrics.gap) {
                Button { router.openRhythm() } label: {
                    rhythmSummary
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint(String(localized: "Opens Rhythm"))

                if let lastCapture {
                    Text(lastCaptureText(lastCapture))
                        .font(StrandFont.caption)
                        .foregroundStyle(StrandPalette.textSecondary)
                    if EcgRhythmConsent.isAccepted(ecgRhythmVersion), let lastRhythm {
                        Text(lastRhythm)
                            .font(StrandFont.caption)
                            .foregroundStyle(StrandPalette.textSecondary)
                    }
                    NoopButton("View ECG captures", systemImage: "list.bullet", kind: .secondary) {
                        showCaptures = true
                    }
                    .sheet(isPresented: $showCaptures, onDismiss: { captureChanges += 1 }) {
                        EcgCapturesView(repo: repo) { showCaptures = false }
                    }
                }
            }
            EcgCaptureControl(onProbeDismissed: { probeDismissals += 1 })
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .background(NoopPanelSurface(tint: StrandPalette.restColor, cornerRadius: 20,
                                     surfaceOpacity: surfaceOpacity))
        .task(id: "\(consentGiven)|\(repo.refreshSeq)") { await load() }
        .task(id: "\(repo.refreshSeq)|\(probeDismissals)|\(captureChanges)|\(ecgRhythmVersion)") {
            await loadLastCapture()
        }
        .onReceive(NotificationCenter.default.publisher(for: EcgRhythmNotifier.capturesDidRefresh)) { _ in
            captureChanges += 1
        }
    }

    private func loadLastCapture() async {
        guard let store = await repo.storeHandle() else { return }
        lastCapture = (try? await store.lastEcgCapture(deviceId: repo.deviceId)) ?? nil
        // The label of the same reading only: a newer one that is not analysed yet shows none.
        let row = ((try? await store.ecgCaptures(deviceId: repo.deviceId, limit: 1)) ?? []).first
        lastRhythm = row?.startTs == lastCapture?.startTs ? row.flatMap(EcgRhythmCopy.badge) : nil
    }

    private func load() async {
        guard consentGiven else {
            night = nil
            loaded = false
            return
        }
        night = await RhythmNight.load(repo)
        loaded = true
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: DashboardCard.ecg.icon)
                .foregroundStyle(StrandPalette.restBright)
                .accessibilityHidden(true)
            Text(DashboardCard.ecg.title.uppercased())
                .font(StrandFont.overlineScaled(11)).tracking(1.0)
                .foregroundStyle(StrandPalette.textPrimary)
            Spacer(minLength: 8)
            Image(systemName: "chevron.right")
                .font(StrandFont.caption)
                .foregroundStyle(StrandPalette.textTertiary)
                .accessibilityHidden(true)
        }
    }

    private var rhythmSummary: some View {
        VStack(alignment: .leading, spacing: 8) {
            header
            if !consentGiven {
                Text(String(localized: "Rhythm is off. Read the disclaimer and turn it on to see last night's picture."))
                    .font(StrandFont.subhead)
                    .foregroundStyle(StrandPalette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let night, night.windows.contains(where: { !$0.poincare.isEmpty }) {
                reading(night)
            } else {
                Text(loaded ? String(localized: "No clear reading yet") : String(localized: "Reading last night…"))
                    .font(StrandFont.subhead)
                    .foregroundStyle(StrandPalette.textSecondary)
            }
            Text(String(localized: "Experimental. Not an ECG and not a diagnosis."))
                .font(StrandFont.footnote)
                .foregroundStyle(StrandPalette.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func reading(_ night: RhythmNight) -> some View {
        let headline = RhythmView.headlineWindow(in: night.windows)
        let label = night.summary.overall
        let sd1 = headline?.sd1.map { String(format: "%.0f", locale: AppLanguage.activeLocale, $0) } ?? "—"
        let sd2 = headline?.sd2.map { String(format: "%.0f", locale: AppLanguage.activeLocale, $0) } ?? "—"
        let day = Date(timeIntervalSince1970: TimeInterval(night.endTs))
            .formatted(.dateTime.month(.abbreviated).day().locale(AppLanguage.activeLocale))
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Label(RhythmView.chipLabel(label), systemImage: RhythmView.statusIcon(label))
                    .font(StrandFont.subhead)
                    .foregroundStyle(StrandPalette.restBright)
                Text(String(localized: "SD1 \(sd1) ms · SD2 \(sd2) ms"))
                    .font(StrandFont.captionNumber)
                    .foregroundStyle(StrandPalette.textPrimary)
                Text(String(localized: "Night ending \(day)"))
                    .font(StrandFont.caption)
                    .foregroundStyle(StrandPalette.textTertiary)
            }
            Spacer(minLength: 8)
            PoincarePlot(points: night.windows.flatMap { $0.poincare }, height: 72)
                .frame(width: 72)
                .background(StrandPalette.surfaceInset, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .allowsHitTesting(false)
        }
    }

    private func lastCaptureText(_ capture: EcgCaptureSummary) -> String {
        let when = Date(timeIntervalSince1970: TimeInterval(capture.startTs))
            .formatted(Date.FormatStyle(date: .abbreviated, time: .shortened).locale(AppLanguage.activeLocale))
        return String(localized: "Last capture: \(when) · records: \(capture.recordCount)")
    }
}

/// The MG-only capture entry. Observes the live link so it appears once the strap identifies itself.
private struct EcgCaptureControl: View {
    let onProbeDismissed: () -> Void
    @EnvironmentObject private var model: AppModel

    var body: some View {
        if let registry = model.deviceRegistry {
            EcgCaptureButton(registry: registry, onProbeDismissed: onProbeDismissed)
        }
    }
}

private struct EcgCaptureButton: View {
    @ObservedObject var registry: DeviceRegistry
    let onProbeDismissed: () -> Void
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var live: LiveState

    @AppStorage(PuffinExperiment.ecgKey) private var optIn = false
    @State private var probeTarget: PairedDevice?
    @State private var wristTarget: PairedDevice?
    @State private var startedHere = false
    @State private var showSettings = false
    @State private var showTestCentre = false

    private var activeDevice: PairedDevice? { registry.devices.first { $0.status == .active } }

    private var state: EcgHomeCardLogic.CaptureButton {
        EcgHomeCardLogic.captureButton(
            isActiveWhoop: activeDevice.map(SourceCoordinator.isWhoop) ?? false,
            isMG: model.isWhoop5MG,
            optIn: optIn,
            mayBeRunning: model.ecgMayBeRunning,
            testCentre: TestCentre.active(.connection),
            connected: live.connected,
            encryptedBond: live.encryptedBond)
    }

    /// True from the confirmation, through the wrist step, until the result is dismissed.
    private var probeFlowOpen: Bool { probeTarget != nil || wristTarget != nil || live.ecgProbe != nil }

    var body: some View {
        let state = self.state
        // The sheets hang off this always-mounted stack, so a disconnect that hides the button does not
        // close whatever is open.
        VStack(alignment: .leading, spacing: 4) {
            if state != .hidden {
                NoopButton("Capture ECG", systemImage: "waveform.path.ecg", kind: .secondary) {
                    tap(state)
                }
                .disabled(state == .needsConnection)
                .padding(.top, NoopMetrics.gap)
                if let hint = hint(state) {
                    Text(hint)
                        .font(StrandFont.caption)
                        .foregroundStyle(StrandPalette.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .modifier(EcgProbeSheets(target: $probeTarget, wristTarget: $wristTarget,
                                 presentsResult: startedHere))
        .sheet(isPresented: $showSettings) {
            routedSheet(SettingsView(focusEcgOptIn: true)) { showSettings = false }
        }
        .sheet(isPresented: $showTestCentre) {
            routedSheet(TestCentreView()) { showTestCentre = false }
        }
        .onChange(of: probeFlowOpen) { open in
            if !open { startedHere = false }
        }
        .onChange(of: live.ecgProbe == nil) { dismissed in
            if dismissed { onProbeDismissed() }
        }
    }

    private func routedSheet(_ screen: some View, done: @escaping () -> Void) -> some View {
        NavigationStack {
            screen
                .background(StrandPalette.surfaceBase.ignoresSafeArea())
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done", action: done).foregroundStyle(StrandPalette.accent)
                    }
                }
        }
        #if os(macOS)
        .frame(minWidth: 560, minHeight: 640)
        #endif
    }

    private func tap(_ state: EcgHomeCardLogic.CaptureButton) {
        switch state {
        case .enableOptIn: showSettings = true
        case .enableTestCentre: showTestCentre = true
        case .capture:
            startedHere = true
            probeTarget = activeDevice
        case .hidden, .needsConnection: break
        }
    }

    private func hint(_ state: EcgHomeCardLogic.CaptureButton) -> String? {
        switch state {
        case .enableOptIn: return String(localized: "Turn on the experimental opt-in in Settings first.")
        case .enableTestCentre: return String(localized: "Turn on Test Centre, Connection first.")
        case .needsConnection: return String(localized: "Connect and pair your strap to capture.")
        case .hidden, .capture: return nil
        }
    }
}
