import Foundation
import UserNotifications

public enum Notifier {
    /// Notifications need an app bundle; the runner lives inside macrest.app so it qualifies.
    public static var available: Bool { Bundle.main.bundleURL.pathExtension == "app" }

    public static func requestAuth() {
        guard available else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    /// Actions for the pre-start prompt. Dismissing it means Skip (as with the old alerter script); clicking it, Run Now.
    public static func registerPromptCategory() {
        guard available else { return }
        let cat = UNNotificationCategory(
            identifier: PreStartPrompt.category,
            actions: [UNNotificationAction(identifier: PreStartPrompt.Answer.run.rawValue, title: "Run Now"),
                      UNNotificationAction(identifier: PreStartPrompt.Answer.postpone.rawValue, title: "Postpone 1 Hour"),
                      UNNotificationAction(identifier: PreStartPrompt.Answer.skip.rawValue, title: "Skip", options: [.destructive])],
            intentIdentifiers: [], options: [.customDismissAction])
        UNUserNotificationCenter.current().setNotificationCategories([cat])
    }

    public static func postPrompt(plan name: String, token: String, minutes: Int) {
        guard available else { return }
        let c = UNMutableNotificationContent()
        c.title = "Backup of “\(name)” starts in \(minutes) minutes"
        c.body = "Run now, postpone an hour, or skip this one. No answer means it runs."
        c.categoryIdentifier = PreStartPrompt.category
        c.userInfo = ["token": token]
        c.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "prompt-" + token, content: c, trigger: nil))
    }

    /// Maps a notification response to a prompt answer, if it was a prompt.
    public static func promptAnswer(_ r: UNNotificationResponse) -> (token: String, answer: PreStartPrompt.Answer)? {
        guard let token = r.notification.request.content.userInfo["token"] as? String else { return nil }
        switch r.actionIdentifier {
        case PreStartPrompt.Answer.postpone.rawValue: return (token, .postpone)
        case PreStartPrompt.Answer.skip.rawValue, UNNotificationDismissActionIdentifier: return (token, .skip)
        default: return (token, .run)
        }
    }

    /// The plan a notification is about: clicking it opens macrest with that plan selected.
    public static let openPlan = Notification.Name(Identity.bundleID + ".open-plan")
    public static func plan(of r: UNNotificationResponse) -> String? { r.notification.request.content.userInfo["plan"] as? String }

    public static func post(_ title: String, _ body: String, planID: String? = nil) {
        guard available else { return }
        let c = UNMutableNotificationContent()
        c.title = title; c.body = body; c.sound = .default
        if let p = planID { c.userInfo = ["plan": p] }
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
    }
}
