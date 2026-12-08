import XCTest
import UserNotifications
import StrandAnalytics
import WhoopStore
@testable import Strand

final class EcgRhythmAlertTests: XCTestCase {
    private var defaults: UserDefaults!
    private let suite = "EcgRhythmAlertTests"
    private let start = 1_760_000_000

    override func setUp() {
        defaults = UserDefaults(suiteName: suite)
        defaults.removePersistentDomain(forName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
    }

    private func store(rhythm: String = "possibleAfib", confidence: Double = 0.97) async throws -> WhoopStore {
        let store = try await WhoopStore.inMemory()
        let row = EcgCaptureRow(deviceId: "d", startTs: start, endTs: start + 59, recordCount: 60,
                                sampleCount: 30_000, sampleRateHz: 500, rateConfidence: 1, rateStatus: "calibrated",
                                quality: 1, usableSeconds: 60, beatCount: 70, meanHr: 70, analysisVersion: 1)
        try await store.saveDerivedEcgCapture(row, replacingStartTs: [])
        try await store.saveEcgRhythm(basis: row, rhythmClass: rhythm, confidence: confidence, modelVersion: "rr-1")
        return store
    }

    private func run(_ store: WhoopStore, authorized: Bool = true) async -> Int {
        await EcgRhythmNotifier.run(store: store, deviceId: "d", now: start + 100, defaults: defaults,
                                    isAuthorized: { authorized }, post: { _ in true }).count
    }

    private func consent() {
        defaults.set(EcgRhythmConsent.currentVersion, forKey: EcgRhythmConsent.acceptedVersionKey)
    }

    func testAlertsOncePerCapture() async throws {
        let store = try await store()
        consent()
        let first = await run(store)
        let second = await run(store)
        XCTAssertEqual([first, second], [1, 0])
    }

    func testAFailedPostDoesNotSpendTheAlert() async throws {
        let store = try await store()
        consent()
        let failed = await EcgRhythmNotifier.run(store: store, deviceId: "d", now: start + 100, defaults: defaults,
                                                 isAuthorized: { true }, post: { _ in false })
        XCTAssertTrue(failed.isEmpty)
        let retried = await run(store)
        XCTAssertEqual(retried, 1)
    }

    func testOnlyTheMatchingClaimIsReleased() async throws {
        let store = try await store()
        let claimed = try await store.claimEcgRhythmAlert(deviceId: "d", startTs: start, at: 1)
        try await store.releaseEcgRhythmAlert(deviceId: "d", startTs: start, at: 2)
        let stillHeld = try await store.claimEcgRhythmAlert(deviceId: "d", startTs: start, at: 3)
        try await store.releaseEcgRhythmAlert(deviceId: "d", startTs: start, at: 1)
        let reclaimed = try await store.claimEcgRhythmAlert(deviceId: "d", startTs: start, at: 4)
        XCTAssertEqual([claimed, stillHeld, reclaimed], [true, false, true])
    }

    func testBadgeNeverPutsAConfidenceOnAReadingWithoutThePattern() async throws {
        let expected = [
            ("sinus", "No AFib-like pattern · cannot rule out AFib"),
            ("possibleAfib", "Possible AFib pattern · confidence 97%"),
            ("inconclusive", "Inconclusive"),
            ("unreadable", "Unreadable"),
        ]
        for (rhythm, badge) in expected {
            let store = try await store(rhythm: rhythm)
            let capture = try await store.ecgCaptures(deviceId: "d")[0]
            XCTAssertEqual(EcgRhythmCopy.badge(capture), badge)
        }
    }

    func testAnUnknownReasonAssertsNoCause() {
        let retake = "Retake it: sit still, keep a finger on the clasp, for 60 s."
        for rhythm in [EcgRhythmClass.inconclusive, .unreadable] {
            XCTAssertEqual(EcgRhythmCopy.explanation(rhythm, reason: nil, usableSeconds: 60), retake)
        }
        XCTAssertEqual(EcgRhythmCopy.explanation(.inconclusive, reason: .uncertain, usableSeconds: 60),
                       "The beat pattern does not point clearly either way. " + retake)
    }

    func testConsentSwitchAndPermissionGateWithoutSpendingTheAlert() async throws {
        let store = try await store()
        let withoutConsent = await run(store)
        consent()
        defaults.set(false, forKey: EcgRhythmConsent.alertsKey)
        let switchedOff = await run(store)
        defaults.set(true, forKey: EcgRhythmConsent.alertsKey)
        let denied = await run(store, authorized: false)
        let allowed = await run(store)
        XCTAssertEqual([withoutConsent, switchedOff, denied, allowed], [0, 0, 0, 1])
    }

    func testAnOutdatedConsentVersionIsNoConsent() {
        defaults.set("0", forKey: EcgRhythmConsent.acceptedVersionKey)
        XCTAssertFalse(EcgRhythmConsent.isGiven(defaults))
        XCTAssertFalse(EcgRhythmConsent.alertsAllowed(defaults))
    }

    func testOnlyAConfidentAfibResultAlerts() async throws {
        consent()
        for (rhythm, confidence) in [("sinus", 0.99), ("inconclusive", 0), ("unreadable", 0), ("possibleAfib", 0.8)] {
            let store = try await store(rhythm: rhythm, confidence: confidence)
            let count = await run(store)
            XCTAssertEqual(count, 0, rhythm)
        }
    }

    func testNotificationCarriesTheCaptureAndSaysItIsNotADiagnosis() async throws {
        let store = try await store()
        let capture = try await store.ecgCaptures(deviceId: "d")[0]
        let request = EcgRhythmNotifier.request(for: capture)
        XCTAssertEqual(request.content.categoryIdentifier, EcgRhythmNotifier.categoryId)
        XCTAssertEqual(request.content.userInfo[EcgRhythmNotifier.startKey] as? Int, start)
        XCTAssertNil(request.trigger)
        XCTAssertTrue(request.content.body.contains("This is not a diagnosis."))
    }

    func testNoResultIsWordedAsReassurance() {
        let sinus = EcgRhythmCopy.explanation(.sinus, reason: nil, usableSeconds: 58.6)
        XCTAssertEqual(sinus, "No AFib-like pattern found in this 58 s reading. A single reading cannot rule out AFib.")
        for rhythm in EcgRhythmClass.allCases {
            let words = (EcgRhythmCopy.title(rhythm) + " "
                         + EcgRhythmCopy.explanation(rhythm, reason: .uncertain, usableSeconds: 60)).lowercased()
            for banned in ["normal", "healthy", "all clear", "no afib detected", "sinus"] {
                XCTAssertFalse(words.contains(banned), "\(rhythm): \(banned)")
            }
        }
        for rhythm in [EcgRhythmClass.inconclusive, .unreadable] {
            XCTAssertTrue(EcgRhythmCopy.explanation(rhythm, reason: .noisy, usableSeconds: 60).contains("Retake it"))
        }
    }
}
