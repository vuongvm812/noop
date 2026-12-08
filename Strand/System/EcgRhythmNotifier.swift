import Foundation
import UserNotifications
import StrandAnalytics
import WhoopStore

/// The local notification for a possible-AFib ECG reading: on-device only, at most once per capture
/// (`ecgCapture.rhythmAlertedAt`), and only with the rhythm consent, the alert switch and notification
/// permission all in place.
enum EcgRhythmNotifier {
    static let categoryId = "ecg-rhythm"
    static let deviceKey = "deviceId"
    static let startKey = "startTs"
    /// Posted after `refreshAndAlert`, for surfaces that show a stored result.
    static let capturesDidRefresh = Notification.Name("ecgCapturesDidRefresh")

    /// The one classifying refresh of the app, so that no result is stored without its chance to alert.
    static func refreshAndAlert(store: WhoopStore, deviceId: String) async throws {
        if EcgRhythmConsent.isGiven() {
            try await EcgCaptureAnalyzer.refreshWithRhythm(store: store, deviceId: deviceId)
        } else {
            try await EcgCaptureAnalyzer.refresh(store: store, deviceId: deviceId)
        }
        await run(store: store, deviceId: deviceId)
        await MainActor.run { NotificationCenter.default.post(name: capturesDidRefresh, object: nil) }
    }

    /// Returns the notifications handed to the system.
    @discardableResult
    static func run(store: WhoopStore, deviceId: String, now: Int = Int(Date().timeIntervalSince1970),
                    defaults: UserDefaults = .standard,
                    isAuthorized: () async -> Bool = systemAuthorized,
                    post: (UNNotificationRequest) async -> Bool = systemPost) async -> [UNNotificationRequest] {
        guard EcgRhythmConsent.alertsAllowed(defaults), await isAuthorized() else { return [] }
        let captures = (try? await store.ecgCaptures(deviceId: deviceId)) ?? []
        var posted = [UNNotificationRequest]()
        for capture in EcgRhythmPass.alertCandidates(captures, now: now) {
            // Claimed before posting, so two refreshes cannot both raise it.
            guard (try? await store.claimEcgRhythmAlert(deviceId: deviceId, startTs: capture.startTs,
                                                        at: now)) == true else { continue }
            let request = request(for: capture)
            guard await post(request) else {
                // A failed post must not spend the only alert of this capture.
                try? await store.releaseEcgRhythmAlert(deviceId: deviceId, startTs: capture.startTs, at: now)
                continue
            }
            posted.append(request)
        }
        return posted
    }

    static func request(for capture: EcgCaptureRow) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = String(localized: "ECG rhythm check")
        content.body = EcgRhythmCopy.alertBody(time: EcgCaptureText.date(capture.startTs))
        content.sound = .default
        content.categoryIdentifier = categoryId
        content.userInfo = [deviceKey: capture.deviceId, startKey: capture.startTs]
        return UNNotificationRequest(identifier: "\(categoryId)-\(capture.deviceId)-\(capture.startTs)",
                                     content: content, trigger: nil)
    }

    /// Withdraw every rhythm alert, delivered or pending. Used when the consent is revoked.
    static func removeAll() async {
        let center = UNUserNotificationCenter.current()
        let prefix = "\(categoryId)-"
        let delivered = await center.deliveredNotifications().map(\.request.identifier)
        center.removeDeliveredNotifications(withIdentifiers: delivered.filter { $0.hasPrefix(prefix) })
        let pending = await center.pendingNotificationRequests().map(\.identifier)
        center.removePendingNotificationRequests(withIdentifiers: pending.filter { $0.hasPrefix(prefix) })
    }

    static func requestAuthorization() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    static func systemAuthorized() async -> Bool {
        await UNUserNotificationCenter.current().notificationSettings().authorizationStatus == .authorized
    }

    private static func systemPost(_ request: UNNotificationRequest) async -> Bool {
        do {
            try await UNUserNotificationCenter.current().add(request)
            return true
        } catch {
            return false
        }
    }
}
