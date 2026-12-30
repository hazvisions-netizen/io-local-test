import EventKit
import Foundation

/// A reminder as the relay sends and receives it. `due` is ISO 8601, or nil when there is no time.
struct ReminderItem: Codable, Sendable, Hashable {
    let title: String
    let due: String?
}

/// Apple Reminders as the rest of Lens uses it. Reminders made here sync through iCloud like any other, and their alerts are
/// ordinary phone notifications, which the glasses mirror. What is in the lists is kept by `DayKeeper`.
@MainActor
final class RemindersBridge {
    static let shared = RemindersBridge()

    private let store = EKEventStore()

    /// Asks once; afterwards returns what the person chose.
    func allowed() async -> Bool {
        switch EKEventStore.authorizationStatus(for: .reminder) {
        case .fullAccess: return true
        case .notDetermined:
            let yes = (try? await store.requestFullAccessToReminders()) ?? false
            DayKeeper.shared.changed()
            return yes
        default: return false
        }
    }

    /// Adds one reminder to the list for new ones, unless it is on a list already. Returns false if Reminders access was
    /// refused or saving failed.
    @discardableResult
    func add(_ item: ReminderItem) async -> Bool { await DayKeeper.shared.add(item) }

    private var sending = false, again = false
    /// The relay has none of them, as far as this run of Lens knows.
    private var emptied = false

    /// Sends the open reminders of the chosen lists to the desktop so the glance screen can show what is next: only with
    /// Reminders switched on as the to-dos. Switched off, the relay is told once that there are none, so that it lets go of
    /// those it had. One at a time, so that an older list does not arrive after a newer one.
    func sync() async {
        guard !sending else { return again = true }
        sending = true
        defer { sending = false }
        repeat {
            again = false
            guard let relay = Relay.current, let items = await DayKeeper.shared.forRelay() else { return }
            if items.isEmpty, emptied { continue }
            emptied = (try? await relay.saveReminders(items)) != nil && items.isEmpty
        } while again
    }

    nonisolated static func date(_ text: String) -> Date? {
        let plain = ISO8601DateFormatter()
        if let date = plain.date(from: text) { return date }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: text)
    }
}
