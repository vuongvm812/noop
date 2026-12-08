import XCTest
@testable import Strand

/// Body Battery reaches an already-saved Today layout once.
final class BodyBatteryLayoutMigrationTests: XCTestCase {

    private func withDefaults(_ body: (UserDefaults) -> Void) {
        let suite = "BodyBatteryLayoutMigrationTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        body(defaults)
    }

    func testSavedLayoutGainsTheTileAndCardOnce() {
        withDefaults { defaults in
            defaults.set("charge,rest,steps", forKey: KeyMetricPrefs.layoutKey)
            defaults.set(DashboardCardPrefs.encode([.stress, .hrv]), forKey: DashboardCardPrefs.selectionKey)
            KeyMetricPrefs.runBodyBatteryMigration(defaults)
            KeyMetricPrefs.runBodyBatteryMigration(defaults)
            XCTAssertEqual(defaults.string(forKey: KeyMetricPrefs.layoutKey), "charge,rest,bodyBattery,steps")
            XCTAssertEqual(DashboardCardPrefs.decodeEnabled(defaults.string(forKey: DashboardCardPrefs.selectionKey)!),
                           [.bodyBattery, .stress, .hrv])
            // Removing it afterwards sticks.
            defaults.set("charge", forKey: KeyMetricPrefs.layoutKey)
            KeyMetricPrefs.runBodyBatteryMigration(defaults)
            XCTAssertEqual(defaults.string(forKey: KeyMetricPrefs.layoutKey), "charge")
        }
    }

    func testUnsavedLayoutStaysUnsavedAndTheDefaultsListIt() {
        withDefaults { defaults in
            KeyMetricPrefs.runBodyBatteryMigration(defaults)
            XCTAssertNil(defaults.string(forKey: KeyMetricPrefs.layoutKey))
            XCTAssertNil(defaults.string(forKey: DashboardCardPrefs.selectionKey))
        }
        XCTAssertTrue(KeyMetric.defaultOrder.contains(.bodyBattery))
        XCTAssertTrue(DashboardCard.defaultSelection.contains(.bodyBattery))
        XCTAssertEqual(KeyMetric.bodyBattery.rawValue, "bodyBattery")
        XCTAssertEqual(DashboardCard.bodyBattery.rawValue, "bodyBattery")
    }
}
