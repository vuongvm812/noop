import SwiftUI
import StrandDesign
import StrandAnalytics

/// The ECG clasp side of the HRV reading sheet. It never shows an HRV figure before the banked ECG has been
/// synced and analysed.
struct ClaspHrvPanel: View {
    @ObservedObject var controller: ClaspHrvController
    /// The Today card's gates for starting a capture now.
    let gate: EcgHomeCardLogic.CaptureButton

    @EnvironmentObject private var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: NoopMetrics.gap) {
            StrandCard(padding: 24, tint: StrandPalette.restColor) {
                VStack(spacing: 14) { stage }
                    .frame(maxWidth: .infinity)
            }
            controls
            if case .result(let result) = controller.state { resultTiles(result.reading) }
        }
    }

    @ViewBuilder private var stage: some View {
        switch controller.state {
        case .idle:
            headline(String(localized: "Hold the two indents on the clasp with your other hand for 60 seconds."))
            note(String(localized: "Sit still. NOOP is not a medical device and this is not an ECG test or a diagnosis."))
        case .liveCapture(let remaining):
            countdown(remaining, of: ClaspHrvFlow.captureSeconds, label: String(localized: "Recording ECG"))
            EcgLiveQualityView(monitor: model.ecgLive)
            note(String(localized: "Keep holding the clasp until the countdown ends."))
        case .stopping:
            ProgressView()
            headline(String(localized: "Stopping the capture…"))
        case .syncing(let elapsed):
            countdown(ClaspHrvFlow.syncTimeoutSeconds - elapsed, of: ClaspHrvFlow.syncTimeoutSeconds,
                      label: String(localized: "Syncing fine-grained ECG…"))
            note(String(localized: "You can let go of the clasp. Keep the strap nearby."))
        case .analysing:
            ProgressView()
            headline(String(localized: "Analysing the ECG…"))
        case .result(let result):
            headline(String(localized: "RMSSD \(Int(result.reading.rmssd.rounded())) milliseconds"))
            note(String(localized: "From the banked ECG waveform. Save this reading to keep it in your trends."))
        case .failed(let failure):
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(StrandPalette.statusWarning)
                .accessibilityHidden(true)
            headline(Self.message(failure))
            note(String(localized: "Nothing was saved."))
        }
    }

    private func countdown(_ remaining: Int, of total: Int, label: String) -> some View {
        VStack(spacing: 8) {
            Text(label)
                .font(StrandFont.headline)
                .foregroundStyle(StrandPalette.textPrimary)
            Text(String(localized: "\(remaining) s"))
                .font(StrandFont.number(48))
                .foregroundStyle(StrandPalette.metricPurple)
                .monospacedDigit()
            ProgressView(value: Double(total - remaining), total: Double(total))
                .tint(StrandPalette.restBright)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue(String(localized: "\(remaining) seconds left"))
    }

    private func headline(_ text: String) -> some View {
        Text(text)
            .font(StrandFont.subhead)
            .foregroundStyle(StrandPalette.textPrimary)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(StrandFont.footnote)
            .foregroundStyle(StrandPalette.textTertiary)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                if controller.flow.isActive {
                    NoopButton("Cancel", systemImage: "stop.fill", kind: .secondary) { controller.cancel() }
                } else {
                    NoopButton(startLabel, systemImage: "waveform.path.ecg", kind: .primary) {
                        controller.start(ClaspHrvAppStrap(model))
                    }
                    .disabled(gate != .capture)
                    if case .result = controller.state {
                        NoopButton(controller.saved ? "Saved" : "Save",
                                   systemImage: controller.saved ? "checkmark.circle.fill" : "square.and.arrow.down",
                                   kind: .secondary) {
                            Task { await controller.save() }
                        }
                        .disabled(controller.saved)
                    }
                }
            }
            if !controller.flow.isActive, let hint = gateHint {
                Text(hint)
                    .font(StrandFont.caption)
                    .foregroundStyle(StrandPalette.statusWarning)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var startLabel: LocalizedStringKey {
        switch controller.state {
        case .failed: return "Retry"
        case .result: return "Take another reading"
        default: return "Start clasp reading"
        }
    }

    private var gateHint: String? {
        switch gate {
        case .enableTestCentre: return String(localized: "Turn on Test Centre, Connection first.")
        case .needsConnection: return String(localized: "Connect and pair your strap to capture.")
        case .enableOptIn: return String(localized: "Turn on the experimental opt-in in Settings first.")
        case .hidden, .capture: return nil
        }
    }

    private func resultTiles(_ reading: EcgHrv.Reading) -> some View {
        StrandCard(padding: 18, tint: StrandPalette.restColor) {
            VStack(alignment: .leading, spacing: 14) {
                Text("YOUR READING").strandOverline()
                HStack(spacing: NoopMetrics.gap) {
                    HrvMetricTile(label: "RMSSD", value: HRVSnapshotView.format(reading.rmssd, "%.0f"),
                                  unit: "ms", accent: StrandPalette.metricPurple)
                    HrvMetricTile(label: "SDNN", value: HRVSnapshotView.format(reading.sdnn, "%.0f"),
                                  unit: "ms", accent: StrandPalette.restBright)
                    HrvMetricTile(label: String(localized: "Mean HR"),
                                  value: HRVSnapshotView.format(reading.meanHr, "%.0f"),
                                  unit: "bpm", accent: StrandPalette.metricRose)
                    HrvMetricTile(label: String(localized: "Beats"), value: "\(reading.beats)",
                                  unit: String(localized: "used"), accent: StrandPalette.metricCyan)
                }
            }
        }
    }

    static func message(_ failure: ClaspHrvFlow.Failure) -> String {
        switch failure {
        case .cannotStart:
            return String(localized: "The capture could not be started. Check that your MG is connected and paired.")
        case .captureAlreadyRunning:
            return String(localized: "An ECG capture may already be running, so NOOP did not start another. Stop it first: open Devices, then the menu on your strap card, choose ECG capture (MG, experimental), then Stop ECG capture.")
        case .interrupted:
            return String(localized: "The capture was interrupted when NOOP left the screen.")
        case .stopNotDelivered:
            return String(localized: "The stop did not reach the strap, so it may still be recording. NOOP sends it again when the strap reconnects.")
        case .syncTimedOut:
            return String(localized: "The sync did not deliver the ECG in time. It appears under ECG captures after a later sync.")
        case .noEcgStored:
            return String(localized: "The strap synced but handed over no ECG for this capture.")
        case .uncalibrated:
            return String(localized: "The ECG could not be timed against your heart rate, so no intervals can be measured from it.")
        case .refused(.uncalibrated):
            return message(.uncalibrated(.noReference))
        case .refused(.tooLittleSignal):
            return String(localized: "Less than 30 seconds of usable signal. Keep the clasp held and your arms still.")
        case .refused(.tooFewBeats):
            return String(localized: "Not enough clean beats. Sit still and try again.")
        case .refused(.tooNoisy):
            return String(localized: "Too many beats were noisy to trust a number. Sit still and try again.")
        case .storage:
            return String(localized: "The capture could not be read from the database.")
        }
    }
}
