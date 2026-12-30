import Foundation

/// An open reminder, copied out of Apple Reminders.
struct HeldReminder: Sendable, Equatable {
    var id: String
    /// The list it is in.
    var list = ""
    var title: String
    var due: Date?
    /// Due at a time of day, and not only on a day.
    var timed = true
    var repeats = false
    var made: Date?
}

/// The open reminders of all lists, and what the glasses are to show of them.
struct ReminderBook: Sendable, Equatable {
    /// How far ahead one with a date is shown.
    static let ahead: TimeInterval = 14 * 86_400

    var open: [HeldReminder] = []

    /// Those in `lists` (nil: in any) that are for the glasses now: with a date first, the soonest first, and one due only
    /// on a day after those with a time that day. Then those without a date, the oldest first.
    func shown(in lists: Set<String>?, _ now: Date) -> [HeldReminder] {
        open.filter { one in
            !Self.plain(one.title).isEmpty && lists?.contains(one.list) != false && one.due.map { $0 <= now + Self.ahead } != false
        }.sorted { a, b in
            let (first, second) = (Self.order(a), Self.order(b))
            if first != second { return first < second }
            let (older, newer) = (a.made ?? .distantPast, b.made ?? .distantPast)
            if older != newer { return older < newer }
            return (a.title, a.id) < (b.title, b.id)
        }
    }

    /// What goes to the relay: those in the lists chosen, and none at all unless Reminders are the to-dos on the glasses.
    func forRelay(on: Bool, in lists: Set<String>?, _ now: Date) -> [HeldReminder] { on ? Array(shown(in: lists, now).prefix(30)) : [] }

    private static func order(_ one: HeldReminder) -> Date {
        guard let due = one.due else { return .distantFuture }
        return one.timed ? due : Calendar.current.startOfDay(for: due).addingTimeInterval(86_399)
    }

    // MARK: Known again

    /// Three bytes by which the glasses name a reminder, whatever has become of its place or its words since. For one that
    /// repeats the date is in it: ticked off twice, on the glasses and here, it must not also end the next time.
    static func tag(_ one: HeldReminder) -> UInt32 {
        tag(of: one.id + (one.repeats ? "|\(Int(one.due?.timeIntervalSince1970 ?? 0))" : ""))
    }

    static func tag(of words: String) -> UInt32 {
        var hash: UInt32 = 2_166_136_261
        for byte in words.utf8 { hash = (hash ^ UInt32(byte)) &* 16_777_619 }
        return max(1, (hash >> 24) ^ (hash & 0xFF_FFFF))
    }

    /// The one with this tag, when there is only one.
    func find(tag: UInt32) -> HeldReminder? {
        let found = open.filter { Self.tag($0) == tag }
        return found.count == 1 ? found[0] : nil
    }

    // MARK: No doubles

    /// Titles as they are compared: case, spaces and a full stop at the end do not tell two apart.
    static func plain(_ title: String) -> String {
        title.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ").trimmingCharacters(in: CharacterSet(charactersIn: ".!? "))
    }

    /// The same thing on the list already: the same words, and no other time.
    func same(as title: String, due: Date?) -> HeldReminder? {
        open.first { one in
            guard Self.plain(one.title) == Self.plain(title) else { return false }
            guard let due, let mine = one.due else { return true }
            return one.timed ? abs(mine.timeIntervalSince(due)) < 60 : Calendar.current.isDate(mine, inSameDayAs: due)
        }
    }

    // MARK: The line for the next one

    /// As the relay words it, without a count of the rest: they are the to-dos under it.
    static func line(_ shown: [HeldReminder], _ now: Date) -> String {
        guard let first = shown.first(where: { $0.due.map { $0 > now - 3600 } ?? true }) else { return "" }
        guard let due = first.due else { return "Next: \(first.title)" }
        return "Next: \(first.title) \u{B7} \(DayWords.due(due, timed: first.timed, now))"
    }
}
