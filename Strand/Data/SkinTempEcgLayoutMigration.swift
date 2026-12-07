import Foundation

/// One-time insertion of the Skin Temp tile, the Skin Temp card and the Rhythm & ECG card into layouts
/// saved before they became defaults. An unset layout already reads the defaults and is left alone. The
/// flag is set on the first run, so an item the user removes afterwards stays removed.
///
/// The Skin Temp halves have a Kotlin twin, `SkinTempLayoutMigration`.
enum SkinTempEcgLayoutMigration {
    static let migrationKey = "today.migratedSkinTempEcg"

    /// The Key Metrics string a customised layout should hold, or nil when nothing changes.
    static func migratedKeyMetrics(_ raw: String) -> String? {
        let enabled = KeyMetricPrefs.decodeEnabled(raw)
        guard !raw.trimmingCharacters(in: .whitespaces).isEmpty,
              !enabled.isEmpty, !enabled.contains(.skinTemp) else { return nil }
        return KeyMetricPrefs.encode(enabled + [.skinTemp])
    }

    /// The Your Cards string a customised layout should hold, or nil when nothing changes.
    static func migratedDashboardCards(_ raw: String) -> String? {
        guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let enabled = DashboardCardPrefs.decodeEnabled(raw)
        let missing = [DashboardCard.skinTemp, .ecg].filter { !enabled.contains($0) }
        guard !missing.isEmpty else { return nil }
        return DashboardCardPrefs.encode(enabled + missing)
    }

    static func run(_ defaults: UserDefaults = .standard) {
        guard !defaults.bool(forKey: migrationKey) else { return }
        if let next = migratedKeyMetrics(defaults.string(forKey: KeyMetricPrefs.layoutKey) ?? "") {
            defaults.set(next, forKey: KeyMetricPrefs.layoutKey)
        }
        if let next = migratedDashboardCards(defaults.string(forKey: DashboardCardPrefs.selectionKey) ?? "") {
            defaults.set(next, forKey: DashboardCardPrefs.selectionKey)
        }
        defaults.set(true, forKey: migrationKey)
    }
}
