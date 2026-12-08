import Foundation
import StrandAnalytics

/// A capture prepared once for drawing: a min/max pyramid, so a redraw while zooming or panning costs
/// about one lookup per pixel column however long the capture is.
struct EcgWaveformModel: Sendable {
    struct Column: Equatable, Sendable {
        let low: Int32
        let high: Int32
    }

    private static let factor = 4
    /// Fewest samples on screen at full zoom.
    static let minVisible = 50.0

    let analysis: EcgCaptureAnalysis
    let low: Int32
    let high: Int32
    private let levels: [[Column]]

    init(analysis: EcgCaptureAnalysis) {
        self.analysis = analysis
        var level = analysis.samples.map { Column(low: $0, high: $0) }
        var levels = [level]
        while level.count > EcgWaveformModel.factor {
            level = stride(from: 0, to: level.count, by: EcgWaveformModel.factor).map { i in
                EcgWaveformModel.merge(level[i..<min(level.count, i + EcgWaveformModel.factor)])
            }
            levels.append(level)
        }
        self.levels = levels
        // Scaled to the usable records, so rails and artefact do not flatten the trace; the whole range
        // when nothing is usable.
        var bottom = Int32.max
        var top = Int32.min
        for span in analysis.spans where span.quality.isUsable {
            for i in span.start..<(span.start + span.count) {
                bottom = min(bottom, analysis.samples[i])
                top = max(top, analysis.samples[i])
            }
        }
        low = bottom <= top ? bottom : analysis.samples.min() ?? 0
        high = bottom <= top ? top : analysis.samples.max() ?? 0
    }

    var sampleCount: Int { analysis.samples.count }

    private static func merge(_ columns: ArraySlice<Column>) -> Column {
        var low = Int32.max
        var high = Int32.min
        for c in columns {
            low = min(low, c.low)
            high = max(high, c.high)
        }
        return Column(low: low, high: high)
    }

    /// A start and length inside the capture.
    func clamp(start: Double, visible: Double) -> (start: Double, visible: Double) {
        let total = Double(max(1, sampleCount))
        let length = min(total, max(EcgWaveformModel.minVisible, visible))
        return (max(0, min(start, total - length)), length)
    }

    /// One min/max per drawn column for the samples `start ..< start + visible`.
    func columns(start: Double, visible: Double, width: Int) -> [Column] {
        guard sampleCount > 0, width > 0, visible > 0 else { return [] }
        let perColumn = visible / Double(width)
        var depth = 0
        var size = 1.0
        while depth + 1 < levels.count && size * Double(EcgWaveformModel.factor) <= perColumn {
            depth += 1
            size *= Double(EcgWaveformModel.factor)
        }
        let level = levels[depth]
        let count = min(width, Int(visible.rounded(.up)))
        let step = visible / Double(count)
        var out = [Column]()
        out.reserveCapacity(count)
        for i in 0..<count {
            let from = Int((start + Double(i) * step) / size)
            if from >= level.count { break }
            // The last column rounds up, so a trailing partial bucket is still drawn.
            let end = i == count - 1 ? ((start + visible) / size).rounded(.up)
                                     : (start + Double(i + 1) * step) / size
            let to = max(from + 1, min(level.count, Int(end)))
            out.append(EcgWaveformModel.merge(level[from..<to]))
        }
        return out
    }

    /// Grid spacing in samples: a round number of seconds when calibrated, of samples otherwise.
    func gridStep(visible: Double) -> Double {
        let unit = analysis.calibration.rateHz ?? 1
        let target = visible / unit / 6
        var step = analysis.calibration.rateHz == nil ? 10.0 : 0.2
        let multipliers = [2.0, 2.5, 2.0]
        var i = 0
        while step < target {
            step *= multipliers[i % multipliers.count]
            i += 1
        }
        return step * unit
    }
}
