import Foundation
import UserNotifications

public enum Notifier {
    /// Notifications need an app bundle; the runner lives inside macrest.app so it qualifies.
    public static var available: Bool { Bundle.main.bundleURL.pathExtension == "app" }

    public static func requestAuth() {
        guard available else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    public static func post(_ title: String, _ body: String) {
        guard available else { return }
        let c = UNMutableNotificationContent()
        c.title = title; c.body = body; c.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
    }
}
