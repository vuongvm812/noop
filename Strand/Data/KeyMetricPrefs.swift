import Foundation
import SwiftUI

// MARK: - Editable Key-Metrics layout (#251)
//
// The Today screen's "Key Metrics" grid was a fixed list of ten tiles in one order. This lets the user
// choose WHICH tiles show and in WHAT order, with the default being the original order so nothing changes
// for anyone who never opens the editor. Persistence is display-only — no metric is computed or stored
// differently; this just decides which of the already-computed tiles render and in what sequence.
//
// Stored as a single comma-joined string of metric keys in @AppStorage (UserDefaults), the same
// mechanism every other macOS NOOP preference uses. The Android side mirrors this exactly in
// KeyMetricPrefs.kt (SharedPreferences "today.keyMetrics"). Unknown keys are dropped on read and any
// known key missing from the saved list is appended (disabled) so a future tile addition can't be lost.

/// One of the Today screen's Key-Metric tiles. The rawValue is the stable persisted identifier — keep it
/// byte-identical to the Android `KeyMetric` enum so a backup/restore reads the same layout on either OS.
enum KeyMetric: String, CaseIterable, Identifiable {
    case charge
    case effort
    case rest
    case hrv
    case restingHr
    case bloodOxygen
    case respiratory
    case steps
    case weight
    case calories
    /// Added 2026-08-24 (queue 11c follow-up): Skin Temp was already a "Your Cards" (`DashboardCard`)
    /// option, but was never offered as a Key Metrics tile. In `defaultOrder` since the Home skin temp
    /// change; a customised layout gains it once through `SkinTempEcgLayoutMigration`.
    case skinTemp
    /// Today's stress (#57): the latest level from the one `StressToday` resolver, Garmin's own 0-100 or
    /// NOOP's 0-3. Replaced the #42 Stress card under Heart Rate; tapping it opens the Stress screen.
    case stress
    /// The latest VO₂max (#57), the same value the "Your Cards" VO₂max card shows. Taps through to its
    /// trend detail.
    case vo2max
    /// Body Battery, the 0–100 energy reserve from `BodyBatteryLoader` (a Garmin watch's own when active).
    case bodyBattery

    var id: String { rawValue }

    /// The tile's display label — matches the `StatTile(label:)` text rendered on the grid.
    var title: String {
        switch self {
        case .charge:      return String(localized: "Charge")
        case .effort:      return String(localized: "Effort")
        case .rest:        return String(localized: "Rest")
        case .hrv:         return "HRV"
        case .restingHr:   return String(localized: "Resting HR")
        case .bloodOxygen: return String(localized: "Blood Oxygen")
        case .respiratory: return String(localized: "Respiratory")
        case .steps:       return String(localized: "Steps")
        case .weight:      return String(localized: "Weight")
        case .calories:    return String(localized: "Calories")
        // Same short label the sibling "Your Cards" tile (`DashboardCard.skinTemp`) already uses —
        // reuses its translation key rather than adding a new "Skin Temperature" one for this tile.
        case .skinTemp:    return String(localized: "Skin Temp")
        case .stress:      return String(localized: "Stress")
        // Same label (and translation key) as the "Your Cards" VO₂max card.
        case .vo2max:      return String(localized: "VO₂ Max")
        case .bodyBattery: return String(localized: "Body Battery")
        }
    }

    /// The default grid order when the user hasn't customised the layout. Stress and VO₂max (#57) close
    /// it; a customised layout gains them once through `KeyMetricPrefs.runMigrations`.
    static let defaultOrder: [KeyMetric] = [
        .charge, .effort, .rest, .bodyBattery, .hrv, .restingHr,
        .bloodOxygen, .respiratory, .steps, .weight, .calories, .stress, .vo2max, .skinTemp,
    ]
}

/// Display-only persistence for the Key-Metrics layout. Holds an ORDERED list of the enabled tiles; a
/// tile not in the list is hidden. Mirrors the macOS @AppStorage("today.keyMetrics") + Android side.
enum KeyMetricPrefs {
    /// UserDefaults key — a comma-joined list of `KeyMetric` rawValues in display order.
    static let layoutKey = "today.keyMetrics"

    /// Encode an ordered list of enabled tiles into the stored comma-joined string.
    static func encode(_ metrics: [KeyMetric]) -> String {
        metrics.map(\.rawValue).joined(separator: ",")
    }

    /// Decode the stored string into an ordered list of enabled tiles. An empty/unset string yields the
    /// full default order (so a fresh install shows every tile). Unknown tokens are ignored; this returns
    /// ONLY the enabled tiles in their saved order — the editor pairs it with the disabled remainder.
    static func decodeEnabled(_ raw: String) -> [KeyMetric] {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return KeyMetric.defaultOrder }
        var seen = Set<KeyMetric>()
        var result: [KeyMetric] = []
        for token in trimmed.split(separator: ",") {
            // #1518: trim EACH token, not just the whole string. `KeyMetric(rawValue:)` matches exactly, so
            // "charge, effort" dropped `effort` on the space alone. Kotlin's twin already does this
            // (`KeyMetric.fromRaw(token.trim())`), as does `DashboardCards.decodeEnabled`, so Swift was the
            // only decoder that could lose a tile the user had enabled.
            //
            // Latent rather than live: `encode` joins rawValues with no spaces, and this key is not in the
            // `.noopbak` whitelist, so nothing in the app writes a spaced value today. It is fixed because
            // a decoder that silently drops what it cannot parse should not also be picky about a space —
            // the capabilities decoder in this same change was exactly that, and there it WAS reachable.
            let raw = token.trimmingCharacters(in: .whitespaces)
            if let m = KeyMetric(rawValue: raw), seen.insert(m).inserted {
                result.append(m)
            }
        }
        return result
    }

    // MARK: - Body Battery migration

    /// Set once Body Battery has been added to a saved layout, so removing it sticks.
    static let bodyBatteryMigrationKey = "today.keyMetrics.migratedBodyBattery"

    /// Add the Body Battery tile and Your Cards row to a customised layout, once. A layout never saved
    /// uses the defaults, which already list both. The tile goes after Rest (else first) so the collapsed
    /// grid shows it; the card goes first.
    static func runBodyBatteryMigration(_ defaults: UserDefaults = .standard) {
        guard !defaults.bool(forKey: bodyBatteryMigrationKey) else { return }
        var metrics = decodeEnabled(defaults.string(forKey: layoutKey) ?? "")
        if defaults.string(forKey: layoutKey)?.isEmpty == false, !metrics.isEmpty, !metrics.contains(.bodyBattery) {
            metrics.insert(.bodyBattery, at: metrics.firstIndex(of: .rest).map { $0 + 1 } ?? 0)
            defaults.set(encode(metrics), forKey: layoutKey)
        }
        if let raw = defaults.string(forKey: DashboardCardPrefs.selectionKey), !raw.isEmpty {
            var cards = DashboardCardPrefs.decodeEnabled(raw)
            if !cards.contains(.bodyBattery) {
                cards.insert(.bodyBattery, at: 0)
                defaults.set(DashboardCardPrefs.encode(cards), forKey: DashboardCardPrefs.selectionKey)
            }
        }
        defaults.set(true, forKey: bodyBatteryMigrationKey)
    }

    // MARK: - #57 migration: the Stress card becomes a tile, VO₂max joins

    /// Set once the #57 migration has run, so a tile the user later removes is not put back.
    static let stressVo2MigrationKey = "today.keyMetrics.migratedStressVo2"

    /// The Key Metrics string a CUSTOMISED layout should hold after #57, or nil when nothing changes.
    ///
    /// An empty string is the default layout, which already lists both tiles. A customised one gains the
    /// Stress tile unless the user had hidden the old Stress card (they chose not to see stress on Today,
    /// so that choice carries over), and gains VO₂max. Twin of the Kotlin `KeyMetricPrefs.migratedForStressVo2`.
    static func migratedForStressVo2(keyMetricsRaw: String, hiddenSectionsRaw: String) -> String? {
        let trimmed = keyMetricsRaw.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        var enabled = decodeEnabled(trimmed)
        guard !enabled.isEmpty else { return nil }
        let stressCardHidden = hiddenSectionsRaw.split(separator: ",")
            .contains { $0.trimmingCharacters(in: .whitespaces) == "stress" }
        if !stressCardHidden, !enabled.contains(.stress) { enabled.append(.stress) }
        if !enabled.contains(.vo2max) { enabled.append(.vo2max) }
        let next = encode(enabled)
        return next == trimmed ? nil : next
    }

    /// Run the one-time #57 layout migration against `defaults`: extend a customised Key Metrics layout,
    /// then strip the retired `stress` section from the saved Today order and hidden set. Idempotent;
    /// Today calls it on appear, before reading the layout.
    static func runMigrations(_ defaults: UserDefaults = .standard) {
        guard !defaults.bool(forKey: stressVo2MigrationKey) else { return }
        let hidden = defaults.string(forKey: TodayLayoutPrefs.hiddenKey) ?? ""
        if let next = migratedForStressVo2(keyMetricsRaw: defaults.string(forKey: layoutKey) ?? "",
                                           hiddenSectionsRaw: hidden) {
            defaults.set(next, forKey: layoutKey)
        }
        for key in [TodayLayoutPrefs.orderKey, TodayLayoutPrefs.hiddenKey] {
            if let raw = defaults.string(forKey: key) {
                let clean = TodayLayoutPrefs.stripRetired(raw)
                if clean != raw { defaults.set(clean, forKey: key) }
            }
        }
        defaults.set(true, forKey: stressVo2MigrationKey)
    }
}
