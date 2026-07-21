import AppKit
import UserNotifications

/// UNUserNotificationCenter wrapper. UN requires a real bundle — under
/// `swift run` (no Info.plist / bundle id) it would crash on first touch, so
/// every entry point is guarded and dev builds degrade to a dock bounce.
@MainActor
final class NotificationManager: NSObject, UNUserNotificationCenterDelegate {
    static let shared = NotificationManager()

    /// Set by AppModel: route a notification click to (workspace, channel, message).
    var onOpen: ((_ ws: String, _ ch: String, _ msg: String) -> Void)?

    private var available: Bool { Bundle.main.bundleIdentifier != nil }
    private var activated = false

    /// Call once at launch (bundled builds): claim delegate + ask permission.
    func activate() {
        guard available, !activated else { return }
        activated = true
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    func post(id: String, title: String, subtitle: String?, body: String,
              ws: String, ch: String) {
        guard available else {
            // swift-run dev build: no notification daemon access; bounce the dock.
            if !NSApp.isActive { NSApp.requestUserAttention(.informationalRequest) }
            return
        }
        activate()
        let content = UNMutableNotificationContent()
        content.title = title
        if let subtitle { content.subtitle = subtitle }
        content.body = body
        content.sound = .default
        content.threadIdentifier = ch // one stack per channel in Notification Center
        content.userInfo = ["ws": ws, "ch": ch, "msg": id]
        UNUserNotificationCenter.current()
            .add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
    }

    /// Clear a channel's delivered notifications (user caught up).
    func clear(ch: String) {
        guard available else { return }
        let center = UNUserNotificationCenter.current()
        center.getDeliveredNotifications { delivered in
            let ids = delivered
                .filter { $0.request.content.threadIdentifier == ch }
                .map { $0.request.identifier }
            if !ids.isEmpty { center.removeDeliveredNotifications(withIdentifiers: ids) }
        }
    }

    // MARK: - UNUserNotificationCenterDelegate

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse) async {
        let info = response.notification.request.content.userInfo
        guard let ws = info["ws"] as? String, let ch = info["ch"] as? String else { return }
        let msg = (info["msg"] as? String) ?? ""
        await MainActor.run {
            NSApp.activate(ignoringOtherApps: true)
            self.onOpen?(ws, ch, msg)
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification) async
        -> UNNotificationPresentationOptions {
        // The policy layer already suppressed the visible channel; anything
        // that reaches here should be shown even while the app is frontmost.
        [.banner, .sound]
    }
}
