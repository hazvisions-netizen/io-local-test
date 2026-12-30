import Foundation
import UIKit
import UserNotifications

/// Gives iOS the one notification about lost glasses (`LostGlassesRule`), and takes it back.
@MainActor
final class LostGlasses {
    static let shared = LostGlasses()
    private static let key = "glassesLostNotice", notice = "glasses-lost"

    private var rule: LostGlassesRule {
        get { UserDefaults.standard.data(forKey: Self.key).flatMap { try? JSONDecoder().decode(LostGlassesRule.self, from: $0) } ?? LostGlassesRule() }
        set { if let data = try? JSONEncoder().encode(newValue) { UserDefaults.standard.set(data, forKey: Self.key) } }
    }

    /// The glasses said whether they are open.
    func seen(worn: Bool) {
        if rule.worn != worn { rule.seen(worn: worn) }
    }

    /// The link ended, not by Lens's own doing.
    func down() {
        guard let at = rule.down(at: Date()) else { return }
        let content = UNMutableNotificationContent()
        content.body = LostGlassesRule.words
        content.sound = .default
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: max(1, at.timeIntervalSinceNow), repeats: false)
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: Self.notice, content: content, trigger: trigger))
    }

    /// The glasses are back.
    func back() {
        clear()
        // Asked for with Lens on the screen, once: iOS shows the question a single time.
        guard UIApplication.shared.applicationState == .active else { return }
        Task {
            let center = UNUserNotificationCenter.current()
            guard await center.notificationSettings().authorizationStatus == .notDetermined else { return }
            _ = try? await center.requestAuthorization(options: [.alert, .sound])
        }
    }

    /// The link is up, or was switched off: nothing is missed any more.
    func clear() {
        let center = UNUserNotificationCenter.current()
        if rule.back(at: Date()) { center.removePendingNotificationRequests(withIdentifiers: [Self.notice]) }
        center.removeDeliveredNotifications(withIdentifiers: [Self.notice])
    }
}
