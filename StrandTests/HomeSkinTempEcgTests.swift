import XCTest
@testable import Strand

/// Home Skin Temp + Rhythm & ECG: the one-time layout migration and the card's visibility rules.
/// The raw-value literals match the Kotlin `SkinTempLayoutMigrationTest`, apart from `bodyBattery`,
/// which only the Apple defaults list.
final class HomeSkinTempEcgTests: XCTestCase {

    private func freshDefaults() -> UserDefaults {
        let name = "HomeSkinTempEcgTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        return defaults
    }

    private func cards(_ defaults: UserDefaults) -> [DashboardCard] {
        DashboardCardPrefs.decodeEnabled(defaults.string(forKey: DashboardCardPrefs.selectionKey) ?? "")
    }

    private func metrics(_ defaults: UserDefaults) -> [KeyMetric] {
        KeyMetricPrefs.decodeEnabled(defaults.string(forKey: KeyMetricPrefs.layoutKey) ?? "")
    }

    func testDefaultsMatchTheKotlinRawValues() {
        XCTAssertEqual(KeyMetricPrefs.encode(KeyMetric.defaultOrder),
                       "charge,effort,rest,bodyBattery,hrv,restingHr,bloodOxygen,respiratory,steps,weight,calories,stress,vo2max,skinTemp")
        XCTAssertEqual(DashboardCard.defaultSelection.map(\.rawValue),
                       ["bodyBattery", "stress", "fitnessAge", "vitality", "hrv", "restingHr", "skinTemp", "ecg"])
    }

    func testFreshInstallWritesNoLayoutAndShowsDefaults() {
        let defaults = freshDefaults()
        SkinTempEcgLayoutMigration.run(defaults)
        XCTAssertNil(defaults.string(forKey: KeyMetricPrefs.layoutKey))
        XCTAssertNil(defaults.string(forKey: DashboardCardPrefs.selectionKey))
        XCTAssertTrue(metrics(defaults).contains(.skinTemp))
        XCTAssertTrue(cards(defaults).contains(.skinTemp))
        XCTAssertTrue(cards(defaults).contains(.ecg))
    }

    func testSavedLayoutGainsTheItemsOnce() {
        let defaults = freshDefaults()
        defaults.set("hrv,charge", forKey: KeyMetricPrefs.layoutKey)
        defaults.set(DashboardCardPrefs.encode([.sleep, .hrv]), forKey: DashboardCardPrefs.selectionKey)
        SkinTempEcgLayoutMigration.run(defaults)
        XCTAssertEqual(defaults.string(forKey: KeyMetricPrefs.layoutKey), "hrv,charge,skinTemp")
        XCTAssertEqual(cards(defaults), [.sleep, .hrv, .skinTemp, .ecg])
        SkinTempEcgLayoutMigration.run(defaults)
        XCTAssertEqual(metrics(defaults), [.hrv, .charge, .skinTemp])
        XCTAssertEqual(cards(defaults), [.sleep, .hrv, .skinTemp, .ecg])
    }

    func testRemovalAfterTheMigrationIsRespected() {
        let defaults = freshDefaults()
        defaults.set("hrv", forKey: KeyMetricPrefs.layoutKey)
        defaults.set(DashboardCardPrefs.encode([.hrv]), forKey: DashboardCardPrefs.selectionKey)
        SkinTempEcgLayoutMigration.run(defaults)
        defaults.set("hrv", forKey: KeyMetricPrefs.layoutKey)
        defaults.set(DashboardCardPrefs.encode([.hrv]), forKey: DashboardCardPrefs.selectionKey)
        SkinTempEcgLayoutMigration.run(defaults)
        XCTAssertEqual(metrics(defaults), [.hrv])
        XCTAssertEqual(cards(defaults), [.hrv])
    }

    func testItemsAlreadyChosenAreNotDuplicatedOrMoved() {
        XCTAssertNil(SkinTempEcgLayoutMigration.migratedKeyMetrics("skinTemp,hrv"))
        XCTAssertNil(SkinTempEcgLayoutMigration.migratedDashboardCards(
            DashboardCardPrefs.encode([.ecg, .skinTemp])))
        XCTAssertNil(SkinTempEcgLayoutMigration.migratedKeyMetrics("nope"))
    }

    // MARK: - Capture control visibility

    private func button(whoop: Bool = true, mg: Bool = true, optIn: Bool = true, running: Bool = false,
                        testCentre: Bool = true, connected: Bool = true,
                        bond: Bool = true) -> EcgHomeCardLogic.CaptureButton {
        EcgHomeCardLogic.captureButton(isActiveWhoop: whoop, isMG: mg, optIn: optIn, mayBeRunning: running,
                                       testCentre: testCentre, connected: connected, encryptedBond: bond)
    }

    func testOnlyAPositivelyIdentifiedMGShowsTheButton() {
        XCTAssertEqual(button(), .capture)
        XCTAssertEqual(button(mg: false), .hidden)
        XCTAssertEqual(button(whoop: false), .hidden)
        XCTAssertEqual(button(mg: false, optIn: false), .hidden)
    }

    func testOptInOffRoutesToSettings() {
        XCTAssertEqual(button(optIn: false), .enableOptIn)
        XCTAssertEqual(button(optIn: false, testCentre: false), .enableOptIn)
    }

    func testStopStaysReachableAfterTheOptInIsSwitchedOff() {
        XCTAssertEqual(button(optIn: false, running: true), .capture)
    }

    func testTestCentreAndLinkGatesAreNotBypassed() {
        XCTAssertEqual(button(testCentre: false), .enableTestCentre)
        XCTAssertEqual(button(connected: false), .needsConnection)
        XCTAssertEqual(button(bond: false), .needsConnection)
    }

    // MARK: - Rhythm consent

    func testRhythmDataNeedsBothTheSwitchAndTheCurrentConsent() {
        let current = RhythmConsent.currentVersion
        XCTAssertTrue(RhythmConsent.isGiven(enabled: true, acceptedVersion: current))
        XCTAssertFalse(RhythmConsent.isGiven(enabled: false, acceptedVersion: current))
        XCTAssertFalse(RhythmConsent.isGiven(enabled: true, acceptedVersion: ""))
        XCTAssertFalse(RhythmConsent.isGiven(enabled: true, acceptedVersion: "0.9"))
    }
}
