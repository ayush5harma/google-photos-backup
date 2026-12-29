import Foundation
import PhotosBackupCore
import UserNotifications

/// The notifications Settings > Notifications promises: an automatic run
/// that finished (Core's RunNotification decides whether it is worth one,
/// and never for a run someone started and is watching), and problems that
/// need the person, at most one per kind an hour (ProblemThrottle). The
/// Mac's Notifier; only a held album's notification goes to a place of its
/// own.
@MainActor
final class Notifier: NSObject {
    /// Where a tap on a notification goes.
    var onOpen: ((AppTab) -> Void)?
    nonisolated private static let tabKey = "tab"
    private var throttle = ProblemThrottle()
    /// Held albums count their hour apart: another photo problem must not
    /// swallow a question that waits for an answer.
    private var holdThrottle = ProblemThrottle()
    private var allowed = false
    private let enabled: Bool

    init(enabled: Bool) {
        self.enabled = enabled
    }

    func activate() {
        guard enabled else { return }
        UNUserNotificationCenter.current().delegate = self
    }

    /// What iOS says now. Disabled (screenshot fixtures), it reads as allowed,
    /// so nothing is asked and the switches draw as set.
    @discardableResult
    func refresh() async -> NotificationAccess {
        guard enabled else { return .allowed }
        let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        allowed = [.authorized, .provisional, .ephemeral].contains(status)
        if status == .notDetermined { return .notAsked }
        return allowed ? .allowed : .denied
    }

    func requestAuthorization() async {
        guard enabled else { return }
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
    }

    func runFinished(_ record: RunRecord, settings: BackupSettings) {
        guard settings.notifyWhenFinished, let note = RunNotification(record) else { return }
        post(id: "run-\(record.id)", title: note.title, body: note.body)
    }

    func problem(_ message: String, category: EventCategory, settings: BackupSettings) {
        // The hour starts only with a notification actually shown.
        guard settings.notifyAboutProblems, allowed, throttle.allows(category) else { return }
        post(id: "problem-\(category.rawValue)", title: Self.title(for: category), body: message)
    }

    func heldAlbumAdds(_ message: String, settings: BackupSettings) {
        guard settings.notifyAboutProblems, allowed, holdThrottle.allows(.photos) else { return }
        post(id: "held-albums", title: "Photos are waiting for your answer", body: message, opens: .overview)
    }

    private func post(id: String, title: String, body: String, opens tab: AppTab? = nil) {
        guard enabled, allowed else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        if let tab { content.userInfo = [Self.tabKey: tab.rawValue] }
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
    }

    private static func title(for category: EventCategory) -> String {
        switch category {
        case .account: "Sign in to keep backing up"
        case .photos: "Photos backup stopped"
        case .run: "Backup stopped"
        case .network: "Can't reach Google Photos"
        case .replicate: "Replicate stopped"
        case .app, .messages, .archive: "Photos Backup needs attention"
        }
    }
}

extension Notifier: UNUserNotificationCenterDelegate {
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let raw = response.notification.request.content.userInfo[Self.tabKey] as? String
        if let tab = raw.flatMap(AppTab.init(rawValue:)) {
            Task { @MainActor in self.onOpen?(tab) }
        }
        completionHandler()
    }
}
