import SwiftUI
import StrandAnalytics
import StrandDesign

/// Live signal bar and coaching for a capture in progress. Renders nothing otherwise.
struct EcgLiveQualityView: View {
    @ObservedObject var monitor: EcgLiveMonitor

    var body: some View {
        if monitor.isCapturing {
            let snapshot = monitor.snapshot
            VStack(alignment: .leading, spacing: NoopMetrics.space2) {
                Text(coaching(snapshot.coaching))
                    .font(StrandFont.headline)
                    .foregroundStyle(tint(snapshot.coaching))
                    .fixedSize(horizontal: false, vertical: true)
                GeometryReader { proxy in
                    ZStack(alignment: .leading) {
                        Capsule().fill(StrandPalette.surfaceInset)
                        Capsule().fill(tint(snapshot.coaching))
                            .frame(width: proxy.size.width * CGFloat(snapshot.quality))
                    }
                }
                .frame(height: NoopMetrics.space2)
                .accessibilityElement()
                .accessibilityLabel(String(localized: "Signal quality"))
                .accessibilityValue(Text(snapshot.quality, format: .percent.precision(.fractionLength(0))))
                Text(String(localized: "\(monitor.elapsed) s elapsed"))
                    .font(StrandFont.caption)
                    .foregroundStyle(StrandPalette.textSecondary)
                if let beats = snapshot.beatCount {
                    Text(String(localized: "Beats so far: \(beats) (unverified)"))
                        .font(StrandFont.caption)
                        .foregroundStyle(StrandPalette.textSecondary)
                }
            }
        }
    }

    private func coaching(_ coaching: EcgCoaching) -> String {
        switch coaching {
        case .waiting: return String(localized: "Waiting for the signal…")
        case .holdClasp: return String(localized: "Hold your finger on the clasp")
        case .contactLost: return String(localized: "Contact lost")
        case .keepStill: return String(localized: "Keep still")
        case .good: return String(localized: "Good signal. Keep holding.")
        }
    }

    private func tint(_ coaching: EcgCoaching) -> Color {
        switch coaching {
        case .waiting: return StrandPalette.textSecondary
        case .holdClasp, .keepStill: return StrandPalette.statusWarning
        case .contactLost: return StrandPalette.statusCritical
        case .good: return StrandPalette.statusPositive
        }
    }
}
