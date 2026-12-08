import SwiftUI
import StrandAnalytics
import StrandDesign
import WhoopStore

/// The averaged beat of one capture with its wave edges and intervals, and, when its Experimental switch is
/// on, the capture's pulse arrival time. Computed by the same functions that wrote the stored columns.
struct EcgBeatSection: View {
    let repo: Repository
    let capture: EcgCaptureRow
    let analysis: EcgCaptureAnalysis

    @AppStorage(PuffinExperiment.ecgPulseArrivalKey) private var showsPulse = false
    @State private var morphology: EcgMorphology?
    @State private var pulse: EcgPulseArrivalResult?
    @State private var loaded = false

    var body: some View {
        VStack(alignment: .leading, spacing: NoopMetrics.space2) {
            Text(String(localized: "Average beat"))
                .font(StrandFont.headline)
                .foregroundStyle(StrandPalette.textPrimary)
            if let morphology {
                chart(morphology)
                intervals(morphology)
            } else if !loaded {
                ProgressView()
            } else if analysis.calibration.isCalibrated {
                note(String(localized: "Not enough alike beats to build an average."))
            } else {
                note(String(localized: "Intervals need a calibrated sample rate."))
            }
            if showsPulse && loaded { pulseArrival }
        }
        .task(id: showsPulse) { await load() }
    }

    private func load() async {
        // Hides the pulse block while a recompute is pending, so it cannot report a read that has not run.
        loaded = false
        let analysis = self.analysis
        let capture = self.capture
        let wantsPulse = showsPulse
        let store = await repo.storeHandle()
        let result = await Task.detached(priority: .userInitiated) {
            () -> (EcgMorphology?, EcgPulseArrivalResult?) in
            var pulse: EcgPulseArrivalResult?
            if wantsPulse, analysis.calibration.isCalibrated, let store {
                pulse = try? await EcgBeatMetrics.pulseArrival(store: store, capture: capture, analysis: analysis)
            }
            return (EcgBeatMetrics.morphology(analysis), pulse)
        }.value
        (morphology, pulse) = result
        loaded = true
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(StrandFont.caption)
            .foregroundStyle(StrandPalette.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func chart(_ beat: EcgMorphology) -> some View {
        Canvas { context, size in
            guard beat.template.count > 1, let low = beat.template.min(), let high = beat.template.max(),
                  high > low else { return }
            let x = { (i: Int) -> CGFloat in CGFloat(i) / CGFloat(beat.template.count - 1) * size.width }
            let y = { (v: Double) -> CGFloat in
                size.height - 8 - CGFloat((v - low) / (high - low)) * (size.height - 28)
            }
            let marks: [(index: Int?, label: String, tint: Color)] = [
                (beat.fiducials.pOnset, "P", StrandPalette.restBright),
                (beat.fiducials.pOffset, "", StrandPalette.restBright),
                (beat.fiducials.qrsOnset, "QRS", StrandPalette.accent),
                (beat.fiducials.qrsOffset, "", StrandPalette.accent),
                (beat.fiducials.tOffset, "T", StrandPalette.statusWarning),
            ]
            for mark in marks {
                guard let i = mark.index else { continue }
                var line = Path()
                line.move(to: CGPoint(x: x(i), y: 14))
                line.addLine(to: CGPoint(x: x(i), y: size.height))
                context.stroke(line, with: .color(mark.tint), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                context.draw(Text(verbatim: mark.label).font(StrandFont.footnote).foregroundColor(mark.tint),
                             at: CGPoint(x: x(i) + 2, y: 2), anchor: .topLeading)
            }
            var trace = Path()
            for (i, value) in beat.template.enumerated() {
                let point = CGPoint(x: x(i), y: y(value))
                if i == 0 { trace.move(to: point) } else { trace.addLine(to: point) }
            }
            context.stroke(trace, with: .color(StrandPalette.textPrimary), lineWidth: 1.5)
            let peaks: [(index: Int?, tint: Color)] = [
                (beat.fiducials.pPeak, StrandPalette.restBright),
                (beat.fiducials.tPeak, StrandPalette.statusWarning),
            ]
            for peak in peaks {
                guard let i = peak.index, beat.template.indices.contains(i) else { continue }
                let dot = CGRect(x: x(i) - 3, y: y(beat.template[i]) - 3, width: 6, height: 6)
                context.fill(Path(ellipseIn: dot), with: .color(peak.tint))
            }
        }
        .frame(height: 180)
        .background(StrandPalette.surfaceInset)
        .clipShape(RoundedRectangle(cornerRadius: NoopMetrics.space2, style: .continuous))
        .accessibilityElement()
        .accessibilityLabel(String(localized: "Average beat waveform"))
    }

    private func intervals(_ beat: EcgMorphology) -> some View {
        VStack(alignment: .leading, spacing: NoopMetrics.space1) {
            row(String(localized: "PR interval"), milliseconds(beat.prMs))
            row(String(localized: "QRS duration"), milliseconds(beat.qrsMs))
            row(String(localized: "QT interval"), milliseconds(beat.qtMs))
            row("QTc (Fridericia)", milliseconds(beat.qtcFridericiaMs))
            row("QTc (Bazett)", milliseconds(beat.qtcBazettMs))
            row(String(localized: "P-wave presence (0 to 1)"),
                String(format: "%.2f", locale: AppLanguage.activeLocale, beat.pWaveScore))
            note(String(localized: "Average of \(beat.beatsUsed) beats, relative amplitude in units. Automatic estimates from one lead, not clinical measurements."))
        }
    }

    private func row(_ name: String, _ value: String) -> some View {
        HStack {
            Text(name)
                .font(StrandFont.subhead)
                .foregroundStyle(StrandPalette.textSecondary)
            Spacer()
            Text(value)
                .font(StrandFont.captionNumber)
                .foregroundStyle(StrandPalette.textPrimary)
        }
        .accessibilityElement(children: .combine)
    }

    private func milliseconds(_ value: Double?) -> String {
        guard let value else { return "—" }
        return String(localized: "\(Int(value.rounded())) ms")
    }

    @ViewBuilder
    private var pulseArrival: some View {
        Text(String(localized: "Pulse arrival time"))
            .font(StrandFont.headline)
            .foregroundStyle(StrandPalette.textPrimary)
        if let mean = capture.pttMeanMs ?? pulse?.meanMs, let sd = capture.pttSdMs ?? pulse?.sdMs {
            row(String(localized: "Mean"), milliseconds(mean))
            row(String(localized: "Beat-to-beat spread (SD)"), milliseconds(sd))
            // The count is not stored, so it is shown only when the recompute reproduces the mean above.
            if let pulse, pulse.status == .measured, let recomputed = pulse.meanMs, abs(recomputed - mean) <= 0.5 {
                row(String(localized: "Beats used"), pulse.beatsUsed.formatted(.number.locale(AppLanguage.activeLocale)))
            }
            note(String(localized: "Time from each beat to the pulse reaching your wrist. A relative vascular-timing trend: compare it only with your own captures."))
        } else {
            note(reason(pulse?.status))
        }
    }

    private func reason(_ status: EcgPulseArrivalStatus?) -> String {
        switch status {
        case .noOptical:
            return String(localized: "No optical waveform recorded with this capture. Turn on the ECG raw-data gate in Test Centre before the next one.")
        case .noSubsecond:
            return String(localized: "The optical waveform of this capture was stored without its timing, so it cannot be matched to the beats.")
        case .tooFewWindows, .irregularTiming, .rateDisagrees:
            return String(localized: "The optical timing could not be calibrated for this capture.")
        case .tooFewBeats, .inconsistent:
            return String(localized: "Too few beats had a clear, steady pulse to measure.")
        case .measured, nil:
            return analysis.calibration.isCalibrated
                ? String(localized: "The pulse timing could not be read for this capture.")
                : String(localized: "Intervals need a calibrated sample rate.")
        }
    }
}
