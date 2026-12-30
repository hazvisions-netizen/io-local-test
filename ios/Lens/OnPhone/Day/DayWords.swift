import Foundation

/// Times as the glasses take them. The relay says them the same way (`dueWords` in relay/server.mjs), and the firmware
/// knows "overdue" at the start.
enum DayWords {
    static func written(_ date: Date, _ form: String) -> String {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = form
        return format.string(from: date)
    }
    static func clock(_ date: Date) -> String { written(date, "h:mm a") }
    static func dayTime(_ date: Date) -> String { written(date, "EEE h:mm a") }

    /// When something is due, in a word or two. `timed` false: some time that day, so it is late only the day after.
    static func due(_ due: Date, timed: Bool = true, _ now: Date) -> String {
        let calendar = Calendar.current
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: now), to: calendar.startOfDay(for: due)).day ?? 0
        if timed {
            let late = Int((now.timeIntervalSince(due) / 60).rounded(.down))
            if late >= 1440 { return "overdue \(late / 1440)d" }
            if late >= 60 { return "overdue \(late / 60)h" }
            if late > 0 { return "overdue \(late)m" }
        } else if days < 0 {
            return "overdue \(-days)d"
        }
        switch days {
        case 0: return timed ? clock(due) : "today"
        case 1: return "tmrw"
        case 2..<7: return written(due, "EEE")
        default: return written(due, "MMM d")
        }
    }
}
