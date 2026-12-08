import SwiftUI
import UserNotifications
import StrandAnalytics
import StrandDesign
import WhoopStore

// AFib-style rhythm check of ECG captures: consent, words, and the views that show a result. A fork-only
// exception to upstream's scope (docs/SCOPE.md). Every line here is bound by two rules: it is never a
// diagnosis, and a result without an AFib-like pattern is never reassurance.

/// One-time, versioned opt-in, off until accepted. Without it nothing is classified or shown.
enum EcgRhythmConsent {
    /// Bump on a material change to the wording to ask again.
    static let currentVersion = "1"
    static let acceptedVersionKey = "noopEcgRhythmConsentVersion"
    static let alertsKey = "noopEcgRhythmAlerts"

    static func isAccepted(_ storedVersion: String) -> Bool { storedVersion == currentVersion }

    static func isGiven(_ defaults: UserDefaults = .standard) -> Bool {
        isAccepted(defaults.string(forKey: acceptedVersionKey) ?? "")
    }

    /// Consent plus the alert switch, which is on until turned off.
    static func alertsAllowed(_ defaults: UserDefaults = .standard) -> Bool {
        isGiven(defaults) && (defaults.object(forKey: alertsKey) as? Bool ?? true)
    }

    static var points: [(String, String)] {
        [
            (String(localized: "Unvalidated, and not a medical device"),
             String(localized: "This check has not been validated on your strap and no regulator has reviewed it. It is not a medical ECG and it cannot diagnose anything.")),
            (String(localized: "It can miss atrial fibrillation"),
             String(localized: "A reading without an AFib-like pattern does not rule it out. AFib comes and goes, and this check can overlook it while it is happening.")),
            (String(localized: "It can raise a false alarm"),
             String(localized: "Movement, poor contact, extra beats and other rhythms can look like AFib to it.")),
            (String(localized: "Do not act on it alone"),
             String(localized: "Never start, stop or change medication because of it. If you are worried, talk to a clinician.")),
            (String(localized: "Symptoms come first"),
             EcgRhythmCopy.emergency),
            (String(localized: "Everything stays on your device"),
             String(localized: "The check and its notification run on your device. Nothing is sent anywhere.")),
        ]
    }
}

/// The words for a rhythm result, shared by every surface that shows one.
enum EcgRhythmCopy {
    static var emergency: String {
        String(localized: "If you have chest pain, fainting, severe breathlessness or feel very unwell, call your local emergency number now. Do not wait for this app.")
    }

    static func alertBody(time: String) -> String {
        String(localized: "A pattern consistent with atrial fibrillation was found in your ECG reading from \(time). This is not a diagnosis. Consider talking to a clinician, especially if you have symptoms.")
    }

    static func title(_ rhythm: EcgRhythmClass) -> String {
        switch rhythm {
        case .possibleAfib: return String(localized: "Possible AFib pattern")
        case .sinus: return String(localized: "No AFib-like pattern")
        case .inconclusive: return String(localized: "Inconclusive")
        case .unreadable: return String(localized: "Unreadable")
        }
    }

    /// The stored class of a capture, or nil when it has none.
    static func rhythm(of capture: EcgCaptureRow) -> EcgRhythmClass? {
        capture.rhythmClass.flatMap(EcgRhythmClass.init(rawValue:))
    }

    /// The one-line label for the list and the Today card. A reading without the pattern carries its caveat
    /// and never a confidence: on one line, a high figure would read as reassurance.
    static func badge(_ capture: EcgCaptureRow) -> String? {
        guard let rhythm = rhythm(of: capture) else { return nil }
        if rhythm == .sinus { return String(localized: "No AFib-like pattern · cannot rule out AFib") }
        guard rhythm == .possibleAfib, let percent = confidencePercent(capture) else { return title(rhythm) }
        return String(localized: "\(title(rhythm)) · confidence \(percent)%")
    }

    /// Only a class the model states carries a confidence.
    static func confidencePercent(_ capture: EcgCaptureRow) -> Int? {
        guard let rhythm = rhythm(of: capture), rhythm == .possibleAfib || rhythm == .sinus,
              let confidence = capture.rhythmConfidence else { return nil }
        return Int((confidence * 100).rounded(.down))
    }

    static func explanation(_ rhythm: EcgRhythmClass, reason: EcgRhythmReason?, usableSeconds: Double) -> String {
        switch rhythm {
        case .possibleAfib:
            return String(localized: "A pattern consistent with atrial fibrillation was found in this reading. This is not a diagnosis. Consider talking to a clinician, especially if you have symptoms.")
        case .sinus:
            return String(localized: "No AFib-like pattern found in this \(Int(usableSeconds)) s reading. A single reading cannot rule out AFib.")
        case .inconclusive, .unreadable:
            let retake = String(localized: "Retake it: sit still, keep a finger on the clasp, for 60 s.")
            return why(reason).map { $0 + " " + retake } ?? retake
        }
    }

    /// Nil when the cause is not known, so that none is asserted.
    private static func why(_ reason: EcgRhythmReason?) -> String? {
        switch reason {
        case .uncalibrated: return String(localized: "The sample rate of this reading could not be established.")
        case .tooShort: return String(localized: "It holds less than 30 s of usable signal.")
        case .noisy: return String(localized: "The signal is too noisy to follow the beats.")
        case .tooFewBeats: return String(localized: "Too few steady beats were found.")
        case .heartRate: return String(localized: "The heart rate is below 40 or above 150 bpm, where this check does not work.")
        case .ectopy: return String(localized: "There are many early or extra beats.")
        case .pWavesSeen: return String(localized: "The beats are irregular, but P waves are still visible.")
        case .uncertain: return String(localized: "The beat pattern does not point clearly either way.")
        case .some(EcgRhythmReason.none), nil: return nil
        }
    }
}

/// The rhythm result of one capture, on the capture detail screen.
struct EcgRhythmSection: View {
    let repo: Repository
    let capture: EcgCaptureRow

    @AppStorage(EcgRhythmConsent.acceptedVersionKey) private var acceptedVersion = ""
    @State private var row: EcgCaptureRow?
    @State private var reason: EcgRhythmReason?
    @State private var showConsent = false
    @State private var showHow = false

    private var consented: Bool { EcgRhythmConsent.isAccepted(acceptedVersion) }
    /// The stored result shows at once; the refreshed row replaces it.
    private var shown: EcgCaptureRow { row ?? capture }

    var body: some View {
        StrandCard(padding: NoopMetrics.space3) {
            VStack(alignment: .leading, spacing: NoopMetrics.space2) {
                if !consented {
                    Text(String(localized: "The AFib rhythm check is off."))
                        .font(StrandFont.subhead)
                        .foregroundStyle(StrandPalette.textSecondary)
                    Button(String(localized: "Read about it")) { showConsent = true }
                        .buttonStyle(.noopGhost)
                } else if let rhythm = EcgRhythmCopy.rhythm(of: shown) {
                    Text(EcgRhythmCopy.title(rhythm))
                        .font(StrandFont.headline)
                        .foregroundStyle(rhythm == .possibleAfib ? StrandPalette.statusWarning
                                                                 : StrandPalette.textPrimary)
                    if let percent = EcgRhythmCopy.confidencePercent(shown) {
                        Text(String(localized: "Model confidence \(percent)%"))
                            .font(StrandFont.captionNumber)
                            .foregroundStyle(StrandPalette.textSecondary)
                    }
                    body(EcgRhythmCopy.explanation(rhythm, reason: reason, usableSeconds: shown.usableSeconds))
                    body(EcgRhythmCopy.emergency)
                    Button(String(localized: "How this works")) { showHow = true }
                        .buttonStyle(.noopGhost)
                } else {
                    body(String(localized: "No rhythm result for this reading yet."))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .task(id: consented) { await load() }
        .sheet(isPresented: $showConsent) {
            EcgRhythmConsentGate(onClose: { showConsent = false })
        }
        .sheet(isPresented: $showHow) {
            EcgRhythmHowItWorksView(onClose: { showHow = false })
        }
    }

    private func body(_ text: String) -> some View {
        Text(text)
            .font(StrandFont.footnote)
            .foregroundStyle(StrandPalette.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func load() async {
        guard consented, let store = await repo.storeHandle() else { return }
        try? await EcgRhythmNotifier.refreshAndAlert(store: store, deviceId: capture.deviceId)
        let captures = (try? await store.ecgCaptures(deviceId: capture.deviceId)) ?? []
        guard let fresh = captures.first(where: { $0.startTs == capture.startTs }) else { return }
        row = fresh
        // The reason is not stored. It is shown only when it explains the stored class.
        let result = try? await EcgRhythmPass.classify(store: store, capture: fresh)
        reason = result?.rhythm.rawValue == fresh.rhythmClass ? result?.reason : nil
    }
}

/// The clickwrap in front of the rhythm check.
struct EcgRhythmConsentGate: View {
    let onClose: () -> Void

    @AppStorage(EcgRhythmConsent.acceptedVersionKey) private var acceptedVersion = ""
    @State private var checked = false

    var body: some View {
        VStack(spacing: NoopMetrics.space3) {
            Text(String(localized: "Before you turn on the AFib rhythm check"))
                .font(StrandFont.title2)
                .foregroundStyle(StrandPalette.textPrimary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            ScrollView {
                VStack(alignment: .leading, spacing: NoopMetrics.space3) {
                    ForEach(EcgRhythmConsent.points, id: \.0) { point in
                        VStack(alignment: .leading, spacing: NoopMetrics.space1) {
                            Text(point.0)
                                .font(StrandFont.headline)
                                .foregroundStyle(StrandPalette.textPrimary)
                            Text(point.1)
                                .font(StrandFont.footnote)
                                .foregroundStyle(StrandPalette.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            Toggle(isOn: $checked) {
                Text(String(localized: "I understand it is unvalidated, can miss AFib and can raise false alarms."))
                    .font(StrandFont.footnote)
                    .foregroundStyle(StrandPalette.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .tint(StrandPalette.accent)
            Button(String(localized: "Turn on rhythm check")) {
                acceptedVersion = EcgRhythmConsent.currentVersion
                EcgRhythmNotifier.requestAuthorization()
                onClose()
            }
            .buttonStyle(.noopPrimary)
            .disabled(!checked)
            Button(String(localized: "Not now"), action: onClose)
                .buttonStyle(.noopGhost)
        }
        .padding(NoopMetrics.space4)
        .background(StrandPalette.surfaceBase.ignoresSafeArea())
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 640)
        #endif
    }
}

/// The method and how well it did on public recordings.
struct EcgRhythmHowItWorksView: View {
    let onClose: () -> Void

    private var paragraphs: [String] {
        [
            String(localized: "NOOP finds each beat in the ECG, removes early beats that return to a steady rhythm, and measures how irregular the remaining gaps between beats are. A small model turns that into a label. It needs a calibrated reading with at least 30 s of usable signal."),
            String(localized: "It does not look at the shape of the P wave unless that measurement exists for the reading, and it does not recognise other rhythm problems. It can miss atrial flutter entirely."),
            String(localized: "Tested on public PhysioNet recordings of other people, with chest electrodes, on recordings held back from fitting. It has never been tested against a medical ECG on this strap."),
        ]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: NoopMetrics.space3) {
            Text(String(localized: "How this works"))
                .font(StrandFont.title2)
                .foregroundStyle(StrandPalette.textPrimary)
            ScrollView {
                VStack(alignment: .leading, spacing: NoopMetrics.space3) {
                    ForEach(paragraphs, id: \.self) { text($0) }
                    ForEach(EcgRhythmValidation.lines, id: \.self) { text($0) }
                    text(EcgRhythmCopy.emergency)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Button(String(localized: "Done"), action: onClose)
                .buttonStyle(.noopPrimary)
        }
        .padding(NoopMetrics.space4)
        .background(StrandPalette.surfaceBase.ignoresSafeArea())
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 560)
        #endif
    }

    private func text(_ value: String) -> some View {
        Text(value)
            .font(StrandFont.footnote)
            .foregroundStyle(StrandPalette.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Held-out figures of the current model, from `Tools/ecg_rhythm_validate.py`. Update them together with
/// `EcgRhythmClassifier.baseModelVersion`.
enum EcgRhythmValidation {
    static var lines: [String] {
        [
            String(localized: "On 30 to 60 s pieces that got a definite answer: 98% of AFib pieces were found, 98% of other pieces were not flagged, and 98% of flagged pieces were AFib. 10% of readable pieces were inconclusive and 4% of all pieces unreadable."),
            String(localized: "Counting inconclusive answers as misses, 90% of AFib pieces were flagged and 85% would have notified. About 2 in 100 pieces without AFib were flagged by mistake, and 1 in 100 would have notified."),
            String(localized: "In everyday use AFib is far rarer than in that test, so a larger share of alerts will be false alarms."),
        ]
    }
}

/// The Settings rows: turn the check on (through the consent) or off, and its notification.
struct EcgRhythmSettingsRows: View {
    @AppStorage(EcgRhythmConsent.acceptedVersionKey) private var acceptedVersion = ""
    @AppStorage(EcgRhythmConsent.alertsKey) private var alerts = true
    @State private var showConsent = false
    @State private var showHow = false
    @State private var denied = false

    private var consented: Bool { EcgRhythmConsent.isAccepted(acceptedVersion) }

    var body: some View {
        VStack(alignment: .leading, spacing: NoopMetrics.rowSpacing) {
            Toggle(isOn: Binding(get: { consented },
                                 set: { on in
                if on {
                    showConsent = true
                } else {
                    acceptedVersion = ""
                    Task { await EcgRhythmNotifier.removeAll() }
                }
            })) {
                label(String(localized: "AFib rhythm check (experimental)"))
            }
            if consented {
                Toggle(isOn: Binding(get: { alerts }, set: { on in
                    alerts = on
                    if on { EcgRhythmNotifier.requestAuthorization() }
                })) {
                    label(String(localized: "Notify me about a possible AFib pattern"))
                }
                if alerts && denied {
                    Text(String(localized: "Notifications are off for NOOP in system settings, so no alert can be shown."))
                        .font(StrandFont.caption)
                        .foregroundStyle(StrandPalette.statusWarning)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Button(String(localized: "How this works")) { showHow = true }
                .buttonStyle(.noopGhost)
        }
        .toggleStyle(.switch)
        .tint(StrandPalette.accent)
        .task(id: "\(consented)|\(alerts)") {
            denied = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus == .denied
        }
        .sheet(isPresented: $showConsent) {
            EcgRhythmConsentGate(onClose: { showConsent = false })
        }
        .sheet(isPresented: $showHow) {
            EcgRhythmHowItWorksView(onClose: { showHow = false })
        }
    }

    private func label(_ text: String) -> some View {
        Text(text)
            .font(StrandFont.subhead)
            .foregroundStyle(StrandPalette.textPrimary)
    }
}

/// Opens the capture a tapped notification is about, over whichever screen is showing.
struct EcgCaptureDeepLink: ViewModifier {
    /// False holds the link back, while launch gates still cover the shell.
    private let enabled: Bool

    init(enabled: Bool = true) {
        self.enabled = enabled
    }

    @EnvironmentObject private var router: NavRouter
    @EnvironmentObject private var repo: Repository
    @State private var capture: Opened?

    private struct Opened: Identifiable {
        let row: EcgCaptureRow
        var id: Int { row.startTs }
    }

    private struct Request: Equatable {
        let enabled: Bool
        let link: NavRouter.EcgCaptureLink?
    }

    func body(content: Content) -> some View {
        content
            .task(id: Request(enabled: enabled, link: router.pendingEcgCapture)) { await open() }
            .sheet(item: $capture) { opened in
                NavigationStack {
                    EcgCaptureDetailView(repo: repo, capture: opened.row)
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("Done") { capture = nil }.foregroundStyle(StrandPalette.accent)
                            }
                        }
                }
                #if os(macOS)
                .frame(minWidth: 640, minHeight: 640)
                #endif
            }
    }

    private func open() async {
        guard enabled, let link = router.pendingEcgCapture, let store = await repo.storeHandle() else { return }
        let captures = (try? await store.ecgCaptures(deviceId: link.deviceId)) ?? []
        // A reading regrouped since the alert may now start earlier than the linked second.
        let row = captures.first { $0.startTs == link.startTs }
            ?? captures.first { $0.startTs <= link.startTs && link.startTs <= $0.endTs }
        if let row { capture = Opened(row: row) }
        router.pendingEcgCapture = nil
    }
}
