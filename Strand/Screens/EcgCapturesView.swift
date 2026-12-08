import SwiftUI
import StrandAnalytics
import StrandDesign
import WhoopStore

/// The banked ECG readings of the active strap. Instrumentation, not a medical record.
struct EcgCapturesView: View {
    let repo: Repository
    let onDone: () -> Void

    @State private var captures: [EcgCaptureRow]?
    @AppStorage(EcgRhythmConsent.acceptedVersionKey) private var rhythmVersion = ""

    private var rhythmConsented: Bool { EcgRhythmConsent.isAccepted(rhythmVersion) }

    var body: some View {
        NavigationStack {
            Group {
                if let captures {
                    if captures.isEmpty {
                        message(String(localized: "No ECG captures yet. A capture appears after the strap's next history sync."))
                    } else {
                        List {
                            Section {
                                ForEach(captures, id: \.startTs) { capture in
                                    NavigationLink {
                                        EcgCaptureDetailView(repo: repo, capture: capture)
                                    } label: {
                                        row(capture)
                                    }
                                    .listRowBackground(StrandPalette.surfaceRaised)
                                }
                            } footer: {
                                Text(String(localized: "Experimental. Not a medical ECG and not a diagnosis."))
                                    .font(StrandFont.footnote)
                                    .foregroundStyle(StrandPalette.textTertiary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .scrollContentBackground(.hidden)
                    }
                } else {
                    ProgressView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(StrandPalette.surfaceBase.ignoresSafeArea())
            .navigationTitle(String(localized: "ECG captures"))
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", action: onDone).foregroundStyle(StrandPalette.accent)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 640, minHeight: 520)
        #endif
        .task(id: rhythmConsented) { await load() }
    }

    private func load() async {
        guard let store = await repo.storeHandle() else {
            captures = []
            return
        }
        // Stored rows first: the first classification of a long history takes a while.
        let stored = (try? await store.ecgCaptures(deviceId: repo.deviceId)) ?? []
        if !stored.isEmpty { captures = stored }
        try? await EcgRhythmNotifier.refreshAndAlert(store: store, deviceId: repo.deviceId)
        captures = (try? await store.ecgCaptures(deviceId: repo.deviceId)) ?? []
    }

    private func message(_ text: String) -> some View {
        Text(text)
            .font(StrandFont.subhead)
            .foregroundStyle(StrandPalette.textSecondary)
            .multilineTextAlignment(.center)
            .padding(NoopMetrics.space4)
    }

    private func row(_ capture: EcgCaptureRow) -> some View {
        VStack(alignment: .leading, spacing: NoopMetrics.space1) {
            Text(EcgCaptureText.date(capture.startTs))
                .font(StrandFont.headline)
                .foregroundStyle(StrandPalette.textPrimary)
            Text(EcgCaptureText.summary(capture))
                .font(StrandFont.caption)
                .foregroundStyle(StrandPalette.textSecondary)
            if rhythmConsented, let badge = EcgRhythmCopy.badge(capture) {
                Text(badge)
                    .font(StrandFont.caption)
                    .foregroundStyle(capture.rhythmClass == EcgRhythmClass.possibleAfib.rawValue
                                     ? StrandPalette.statusWarning : StrandPalette.textSecondary)
            }
        }
    }
}

/// The words for a stored capture, shared by the list and the detail header.
enum EcgCaptureText {
    static func date(_ ts: Int) -> String {
        Date(timeIntervalSince1970: TimeInterval(ts))
            .formatted(Date.FormatStyle(date: .abbreviated, time: .shortened).locale(AppLanguage.activeLocale))
    }

    static func summary(_ capture: EcgCaptureRow) -> String {
        let seconds = capture.endTs - capture.startTs + 1
        let quality = Int((capture.quality * 100).rounded())
        if let hr = capture.meanHr {
            return String(localized: "\(seconds) s · quality \(quality)% · \(Int(hr.rounded())) bpm")
        }
        return String(localized: "\(seconds) s · quality \(quality)% · no heart rate")
    }

    static func uncalibratedReason(_ status: EcgRateStatus) -> String {
        switch status {
        case .calibrated: return ""
        case .tooFewRecords: return String(localized: "Too short to measure the sample rate.")
        case .irregularTiming: return String(localized: "The strap's record clock is irregular.")
        case .noReference: return String(localized: "No heart rate was available to check the sample rate against.")
        case .referencesDisagree: return String(localized: "The two heart-rate references disagree.")
        case .tooFewBeats: return String(localized: "Too few beats were found to check the sample rate.")
        case .beatsDisagree: return String(localized: "Heart rate from the waveform does not match the reference.")
        }
    }
}
