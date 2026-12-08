import SwiftUI
import StrandAnalytics
import StrandDesign
import WhoopStore

/// One capture's waveform: zoom and pan, a grid in seconds once the rate is calibrated (sample index
/// otherwise), beat markers and low-quality shading. Amplitude is the strap's own units, never volts.
struct EcgCaptureDetailView: View {
    let repo: Repository
    let capture: EcgCaptureRow

    @State private var model: EcgWaveformModel?
    @State private var loaded = false
    @State private var start = 0.0
    @State private var visible = 0.0
    @State private var dragOrigin: Double?
    @State private var zoomOrigin: Double?

    var body: some View {
        ScrollView {
            content
        }
        .background(StrandPalette.surfaceBase.ignoresSafeArea())
        .task { await load() }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: NoopMetrics.space3) {
            Text(EcgCaptureText.date(capture.startTs))
                .font(StrandFont.title2)
                .foregroundStyle(StrandPalette.textPrimary)
            if let model {
                header(model)
                chart(model)
                controls(model)
                legend(model)
                EcgBeatSection(repo: repo, capture: capture, analysis: model.analysis)
            } else if loaded {
                Text(EcgCaptureText.summary(capture))
                    .font(StrandFont.subhead)
                    .foregroundStyle(StrandPalette.textSecondary)
                Text(String(localized: "The waveform of this capture is no longer stored."))
                    .font(StrandFont.subhead)
                    .foregroundStyle(StrandPalette.textSecondary)
            } else {
                ProgressView()
            }
            EcgRhythmSection(repo: repo, capture: capture)
            Text(String(localized: "Experimental. Not a medical ECG and not a diagnosis."))
                .font(StrandFont.footnote)
                .foregroundStyle(StrandPalette.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(NoopMetrics.space4)
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private func load() async {
        defer { loaded = true }
        guard let store = await repo.storeHandle() else { return }
        let capture = self.capture
        let prepared = await Task.detached(priority: .userInitiated) { () -> EcgWaveformModel? in
            guard let analysis = try? await EcgCaptureAnalyzer.load(store: store, capture: capture) else { return nil }
            return EcgWaveformModel(analysis: analysis)
        }.value
        guard let prepared, prepared.sampleCount > 0 else { return }
        // Opens on five seconds when calibrated, on a few records otherwise.
        let initial = prepared.analysis.calibration.rateHz.map { $0 * 5 } ?? 2_000
        (start, visible) = prepared.clamp(start: 0, visible: initial)
        model = prepared
    }

    @ViewBuilder
    private func header(_ model: EcgWaveformModel) -> some View {
        let analysis = model.analysis
        if let rate = analysis.calibration.rateHz {
            Text(String(localized: "Estimated sample rate \(Int(rate.rounded())) Hz, from the record clock and heart rate."))
                .font(StrandFont.caption)
                .foregroundStyle(StrandPalette.textSecondary)
            if let hr = analysis.meanHr, let beats = analysis.beatCount {
                Text(String(localized: "Beats: \(beats) · mean \(Int(hr.rounded())) bpm"))
                    .font(StrandFont.captionNumber)
                    .foregroundStyle(StrandPalette.textPrimary)
            }
        } else {
            Text(String(localized: "Not calibrated, so the axis counts samples."))
                .font(StrandFont.caption)
                .foregroundStyle(StrandPalette.statusWarning)
            Text(EcgCaptureText.uncalibratedReason(analysis.calibration.status))
                .font(StrandFont.caption)
                .foregroundStyle(StrandPalette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func chart(_ model: EcgWaveformModel) -> some View {
        GeometryReader { proxy in
            Canvas { context, size in
                draw(model, in: context, size: size)
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture()
                    .onChanged { value in
                        let origin = dragOrigin ?? start
                        dragOrigin = origin
                        let perPoint = visible / Double(max(1, proxy.size.width))
                        start = model.clamp(start: origin - Double(value.translation.width) * perPoint,
                                            visible: visible).start
                    }
                    .onEnded { _ in dragOrigin = nil }
            )
            .simultaneousGesture(
                MagnificationGesture()
                    .onChanged { scale in
                        let origin = zoomOrigin ?? visible
                        zoomOrigin = origin
                        zoom(model, to: origin / Double(max(0.05, scale)))
                    }
                    .onEnded { _ in zoomOrigin = nil }
            )
        }
        .frame(height: 260)
        .background(StrandPalette.surfaceInset)
        .clipShape(RoundedRectangle(cornerRadius: NoopMetrics.space2, style: .continuous))
        .accessibilityElement()
        .accessibilityLabel(String(localized: "ECG waveform"))
        .accessibilityValue(EcgCaptureText.summary(capture))
    }

    private func zoom(_ model: EcgWaveformModel, to length: Double) {
        let centre = start + visible / 2
        let clamped = model.clamp(start: centre - length / 2, visible: length)
        (start, visible) = clamped
    }

    private func draw(_ model: EcgWaveformModel, in context: GraphicsContext, size: CGSize) {
        guard visible > 0, size.width > 0 else { return }
        let end = start + visible
        let x = { (sample: Double) -> CGFloat in CGFloat((sample - start) / visible) * size.width }

        for span in model.analysis.spans {
            let from = Double(span.start)
            let to = from + Double(span.count)
            if to < start || from > end { continue }
            if !span.quality.isUsable {
                let tint = span.quality.issues.contains(.noContact) ? StrandPalette.statusCritical
                                                                    : StrandPalette.statusWarning
                context.fill(Path(CGRect(x: x(from), y: 0, width: x(to) - x(from), height: size.height)),
                             with: .color(tint.opacity(0.16)))
            }
            if span.startsRun && span.start > 0 {
                var gap = Path()
                gap.move(to: CGPoint(x: x(from), y: 0))
                gap.addLine(to: CGPoint(x: x(from), y: size.height))
                context.stroke(gap, with: .color(StrandPalette.textTertiary),
                               style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
            }
        }

        let step = model.gridStep(visible: visible)
        var line = (start / step).rounded(.up) * step
        while line <= end {
            var path = Path()
            path.move(to: CGPoint(x: x(line), y: 0))
            path.addLine(to: CGPoint(x: x(line), y: size.height))
            context.stroke(path, with: .color(StrandPalette.hairline), lineWidth: 1)
            context.draw(Text(gridLabel(model, line)).font(StrandFont.footnote)
                            .foregroundColor(StrandPalette.textTertiary),
                         at: CGPoint(x: x(line) + 2, y: size.height - 2), anchor: .bottomLeading)
            line += step
        }

        // One range for the whole capture, so panning never rescales the trace.
        let range = Double(max(1, Int(model.high) - Int(model.low)))
        let y = { (value: Int32) -> CGFloat in
            size.height - 20 - CGFloat(Double(Int(value) - Int(model.low)) / range) * (size.height - 36)
        }
        let columns = model.columns(start: start, visible: visible, width: Int(size.width))
        var trace = Path()
        let spacing = size.width / CGFloat(max(1, columns.count))
        for (i, column) in columns.enumerated() {
            let px = CGFloat(i) * spacing
            if i == 0 { trace.move(to: CGPoint(x: px, y: y(column.low))) }
            trace.addLine(to: CGPoint(x: px, y: y(column.low)))
            if column.high != column.low { trace.addLine(to: CGPoint(x: px, y: y(column.high))) }
        }
        context.stroke(trace, with: .color(StrandPalette.restBright), lineWidth: 1)

        for peak in model.analysis.peaks where Double(peak) >= start && Double(peak) <= end {
            var tick = Path()
            tick.move(to: CGPoint(x: x(Double(peak)), y: 2))
            tick.addLine(to: CGPoint(x: x(Double(peak)), y: 12))
            context.stroke(tick, with: .color(StrandPalette.accent), lineWidth: 2)
        }
    }

    private func gridLabel(_ model: EcgWaveformModel, _ sample: Double) -> String {
        guard let rate = model.analysis.calibration.rateHz else { return "\(Int(sample.rounded()))" }
        let seconds = String(format: "%g", locale: AppLanguage.activeLocale, (sample / rate * 10).rounded() / 10)
        return String(localized: "\(seconds) s")
    }

    private func controls(_ model: EcgWaveformModel) -> some View {
        HStack(spacing: NoopMetrics.space3) {
            Button { zoom(model, to: visible / 2) } label: { Image(systemName: "plus.magnifyingglass") }
                .accessibilityLabel(String(localized: "Zoom in"))
            Button { zoom(model, to: visible * 2) } label: { Image(systemName: "minus.magnifyingglass") }
                .accessibilityLabel(String(localized: "Zoom out"))
            if Double(model.sampleCount) > visible {
                Slider(value: Binding(get: { start },
                                      set: { start = model.clamp(start: $0, visible: visible).start }),
                       in: 0...(Double(model.sampleCount) - visible))
                    .accessibilityLabel(String(localized: "Position in capture"))
            }
        }
        .tint(StrandPalette.accent)
    }

    private func legend(_ model: EcgWaveformModel) -> some View {
        VStack(alignment: .leading, spacing: NoopMetrics.space1) {
            Text(model.analysis.calibration.isCalibrated
                 ? String(localized: "Time in seconds · relative amplitude in units · ticks mark detected beats")
                 : String(localized: "Sample index · relative amplitude in units"))
            Text(String(localized: "Shading marks weak signal or lost contact. Dashed lines mark gaps."))
        }
        .font(StrandFont.caption)
        .foregroundStyle(StrandPalette.textSecondary)
        .fixedSize(horizontal: false, vertical: true)
    }
}
