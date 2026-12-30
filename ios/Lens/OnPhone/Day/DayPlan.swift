import Foundation

/// The calendar as the glasses take it.
struct DayPlan: Sendable, Equatable {
    struct Entry: Sendable, Equatable {
        var title: String
        var start: Date
        var end: Date
        var allDay = false
        var place: String?
        /// Cancelled, or the wearer said no to it.
        var off = false
        var travelMinutes: Int?
    }

    /// The relay keeps twelve in all, and they are for what has a time.
    static let mostAllDay = 3
    static let most = 20
    /// To get out of the door.
    static let margin: TimeInterval = 5 * 60

    /// What is worth sending of what the calendar has: nothing cancelled, declined or over, and no day-long entries in the
    /// place of timed ones. In order of time.
    static func kept(_ all: [Entry], _ now: Date) -> [Entry] {
        let live = all.filter { !$0.off && $0.end > now && !$0.title.isEmpty }.sorted { ($0.start, $0.title) < ($1.start, $1.title) }
        let whole = live.filter(\.allDay).prefix(mostAllDay)
        return (Array(whole) + live.filter { !$0.allDay }.prefix(most - whole.count)).sorted { ($0.start, $0.title) < ($1.start, $1.title) }
    }

    var entries: [Entry]
    let now: Date

    init(_ all: [Entry], _ now: Date) {
        entries = Self.kept(all, now)
        self.now = now
    }

    private var timed: [Entry] { entries.filter { !$0.allDay } }

    static func leave(_ entry: Entry) -> Date? { entry.travelMinutes.map { entry.start - Double($0) * 60 - margin } }

    /// Today's, for the glasses to count down to by their own clock.
    var today: [Entry] { Array(timed.filter { Calendar.current.isDate($0.start, inSameDayAs: now) }.prefix(6)) }

    /// The next one still to come today, if it says where.
    var nextPlace: (start: Date, place: String)? {
        guard let next = today.first(where: { $0.start > now }), let place = Self.short(next.place) else { return nil }
        return (next.start, place)
    }

    /// A place in the few words there is room for: the name before the address. A link to a call is no place.
    static func short(_ place: String?) -> String? {
        guard let place, !place.contains("://") else { return nil }
        let first = place.split(whereSeparator: { ",;\n".contains($0) }).first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        return first.isEmpty ? nil : first
    }

    /// One line: what is on now, or next today or tomorrow. A day-long entry only when there is nothing else.
    var line: String {
        guard let first = timed.first else {
            let whole = entries.filter { $0.start <= now }
            guard let one = whole.first else { return "" }
            return "All day: \(one.title)" + (whole.count > 1 ? " (+\(whole.count - 1))" : "")
        }
        if first.start <= now { return "Now: \(first.title) until \(DayWords.clock(first.end))" }
        if let leave = Self.leave(first) {
            let minutes = Int((leave.timeIntervalSince(now) / 60).rounded(.up))
            if minutes <= 0 { return "Leave now \u{B7} \(first.title) at \(DayWords.clock(first.start))" }
            if minutes <= 60 { return "Leave in \(minutes) min \u{B7} \(first.title)" }
        }
        let when = Calendar.current.isDate(first.start, inSameDayAs: now) ? DayWords.clock(first.start) : DayWords.dayTime(first.start)
        return "Next: \(first.title) \u{B7} \(when)"
    }
}
