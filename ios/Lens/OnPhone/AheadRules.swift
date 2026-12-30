import CryptoKit
import Foundation

/// What is brought up before the wearer asks, worked out from the notes of earlier days, Reminders and the calendar: which promises
/// are open, what bears on a meeting, and the lines themselves. The same rules as relay/ahead.mjs. Nothing here asks anybody
/// anything: the lines go to the glasses as the notes and the calendar have them, so neither ever leaves the phone for it.
enum AheadRules {
    /// Bytes in one line of the glasses' Live page.
    static let line = 120

    /// A line that fits the lens, cut where a reader would pause.
    static func fit(_ text: String, _ rules: BrainRules, most: Int = line) -> String {
        var made = rules.text("fitCard", .string(text), .int(most))
        var room = most - 1
        while made.utf8.count > most, room > 0 {
            made = rules.text("fitCard", .string(made), .int(room))
            room -= 1
        }
        return made
    }

    private static func set(_ words: String) -> Set<String> { Set(words.split(separator: " ").map(String.init)) }
    private static let small = set("the and for with from that this then them they their there have has had will would should could "
        + "can about into over back out off not you your his her our its are was were been being get got let need needs "
        + "must make sure some any all also just still more")
    /// Words a calendar entry has whatever it is about.
    private static let meeting = set("meeting meet sync weekly daily monthly call catch catchup check checkin review standup stand "
        + "session chat discussion discuss time block hold team zoom teams google video")

    /// The words that say what a line is about, without the endings that differ from one telling to the next.
    static func words(_ text: String, titles: Bool = false) -> Set<String> {
        let plain = text.lowercased().decomposedStringWithCompatibilityMapping.unicodeScalars.filter { !(0x300...0x36F).contains($0.value) }
        let words = String(String.UnicodeScalarView(plain)).split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }.map(String.init)
        return Set(words.filter { $0.count > 2 && !small.contains($0) && !(titles && meeting.contains($0)) }
            .map { $0.hasSuffix("es") ? String($0.dropLast(2)) : $0.hasSuffix("s") ? String($0.dropLast()) : $0 })
    }

    /// Whether two lines are the same job told twice: most of the shorter one's words are in the other.
    static func sameJob(_ a: String, _ b: String) -> Bool {
        let one = words(a), other = words(b)
        guard !one.isEmpty, !other.isEmpty else { return tidy(a).lowercased() == tidy(b).lowercased() }
        let (few, many) = one.count <= other.count ? (one, other) : (other, one)
        let shared = few.intersection(many).count
        if few.count == 1 { return shared == 1 && many.count <= 2 }
        return shared >= 2 && Double(shared) / Double(few.count) >= 0.6
    }

    static func tidy(_ text: String) -> String { text.split(whereSeparator: \.isWhitespace).joined(separator: " ") }

    // MARK: Still open

    struct Promise: Sendable, Equatable {
        var id: String
        var text: String
        var since: Date
        var who: String?
    }

    struct Settled: Codable, Sendable, Equatable {
        enum Action: String, Codable, Sendable { case done, later, drop }
        var action: Action
        var at: Date
        var text: String
    }

    static func id(_ day: String, _ text: String) -> String {
        SHA256.hash(data: Data("\(day)\n\(tidy(text).lowercased())".utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
    }

    /// What the wearer took on and has not done, from the notes, newest first: said a whole day ago or more, not ticked off since,
    /// and not answered. Told again on a later day it is one promise, open since the first telling.
    static func open(_ days: [DayNotes], done: [(title: String, at: Date)], settled: [String: Settled], now: Date, most: Int = 3, calendar: Calendar = .current) -> [Promise] {
        let answered = settled.values.filter { $0.action != .later || now.timeIntervalSince($0.at) < 86_400 }
        var found: [Promise] = []
        for notes in days {
            guard let said = DayNotes.start(notes.day, calendar), now >= said + 2 * 86_400 else { continue }
            let names = notes.people.map(\.name) + notes.others.map(\.who)
            for item in notes.mine.map({ (text: $0.task, from: $0.from) }) + notes.necessary.map({ (text: $0.what, from: "") }) {
                let text = tidy(item.text)
                guard !text.isEmpty, !done.contains(where: { $0.at >= said && sameJob($0.title, text) }), !answered.contains(where: { sameJob($0.text, text) }) else { continue }
                if let earlier = found.firstIndex(where: { sameJob($0.text, text) }) {
                    found[earlier].since = min(found[earlier].since, said)
                    continue
                }
                let from = tidy(item.from).lowercased()
                found.append(Promise(id: id(notes.day, text), text: text, since: said, who: from.isEmpty ? nil : names.map(tidy).first { $0.lowercased() == from }))
            }
        }
        return Array(found.prefix(most))
    }

    // MARK: Before a meeting

    /// A meeting that was written up, for whoever keeps those: its day, its title, and what was decided or taken on, a line each.
    struct Past: Sendable, Equatable {
        var day: String
        var title: String
        var lines: [String]
    }

    /// Who is there, where, and what was kept about it or them: at most five lines, none when there is nobody and nothing.
    static func before(_ title: String, people: [String], place: String?, days: [DayNotes], past: [Past], calendar: Calendar = .current) -> [String] {
        let kept = bearing(title, people, days, past, calendar)
        let names = people.map(tidy).filter { !$0.isEmpty && !$0.contains("@") }
        guard !people.isEmpty || !kept.isEmpty else { return [] }
        var lines: [String] = []
        if !names.isEmpty {
            let rest = people.count - min(3, names.count)
            lines.append("With " + names.prefix(3).joined(separator: ", ") + (rest > 0 ? " and \(rest) more" : ""))
        } else if !people.isEmpty {
            lines.append("With \(people.count) other\(people.count == 1 ? "" : "s")")
        }
        // A link to a call is no place.
        if let place = place.map(tidy), !place.isEmpty, !place.contains("://") { lines.append("At \(place)") }
        return lines + kept.prefix(3)
    }

    private static func bearing(_ title: String, _ people: [String], _ days: [DayNotes], _ past: [Past], _ calendar: Calendar) -> [String] {
        let wanted = words(title, titles: true)
        let need = min(2, wanted.count)
        let names = Set(people.flatMap { name -> [String] in
            let whole = tidy(name).lowercased()
            guard !whole.isEmpty, !whole.contains("@") else { return [] }
            return [whole, String(whole.split(separator: " ")[0])].filter { $0.count > 2 }
        })
        func about(_ text: String) -> Bool {
            let low = text.lowercased()
            if names.contains(where: { low.range(of: "(^|[^\\p{L}])\(NSRegularExpression.escapedPattern(for: $0))([^\\p{L}]|$)", options: .regularExpression) != nil }) { return true }
            return need > 0 && wanted.intersection(words(text)).count >= need
        }
        func due(_ when: String) -> String { when.isEmpty ? "" : " (\(when))" }
        // What was decided, what the wearer owes, what is owed to them; the newest of each first.
        var ranked: [(rank: Int, line: String)] = []
        for notes in days {
            let on = DayNotes.start(notes.day, calendar).map { $0.formatted(Date.FormatStyle(locale: Locale(identifier: "en_US")).month(.abbreviated).day()) + ": " } ?? ""
            ranked += notes.decisions.filter(about).map { (0, on + "decided, \($0)") }
            ranked += notes.mine.filter { about($0.task + " " + $0.from) }.map { (1, "You said: \($0.task)\(due($0.due))") }
            ranked += notes.others.filter { about($0.who + " " + $0.task) }.map { (2, "\($0.who) said: \($0.task)\(due($0.due))") }
            ranked += notes.dates.filter { about($0.what) }.map { (3, "\($0.when): \($0.what)") }
            ranked += notes.people.filter { about($0.name) }.map { (4, on + "\($0.name), \($0.note)") }
        }
        for one in past where about(one.title) || one.lines.contains(where: about) { ranked += one.lines.prefix(3).map { (0, $0) } }
        var lines: [String] = []
        // One of each kind before a second of any.
        for turn in 0..<3 {
            for rank in 0...4 {
                let same = ranked.filter { $0.rank == rank }.map(\.line)
                if same.indices.contains(turn), !lines.contains(where: { sameJob($0, same[turn]) }) { lines.append(same[turn]) }
            }
        }
        return lines
    }

    // MARK: Morning and evening

    /// The morning's few lines: at most three things to do, the first thing on the calendar, the weather.
    static func morning(_ day: PhoneDay, yesterday: DayNotes?, done: [(title: String, at: Date)], settled: [String: Settled], now: Date, calendar: Calendar = .current) -> [String] {
        let end = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now)) ?? now + 86_400
        let due = day.reminders.compactMap { one -> (String, Date)? in
            guard let title = one["title"]?.string, let at = one["due"]?.string.flatMap(PhoneDay.date), at < end else { return nil }
            return (title, at)
        }.sorted { $0.1 < $1.1 }.map { "\($0.0) \u{B7} \(PhoneDay.short($0.1, now))" }
        let since = yesterday.flatMap { DayNotes.start($0.day, calendar) } ?? now
        let said = ((yesterday?.necessary ?? []).map { ($0.what, $0.when) } + (yesterday?.mine ?? []).map { ($0.task, $0.due) }).filter { one in
            !done.contains { $0.at >= since && sameJob($0.title, one.0) } && !settled.values.contains { $0.action != .later && sameJob($0.text, one.0) }
        }.map { $0.1.isEmpty ? $0.0 : "\($0.0) (\($0.1))" }
        var lines: [String] = []
        for at in 0..<3 {
            for list in [due, said] where list.indices.contains(at) && lines.count < 3 && !lines.contains(where: { sameJob($0, list[at]) }) { lines.append(list[at]) }
        }
        if let first = day.events.filter({ !$0.allDay && $0.end > now && calendar.isDate($0.start, inSameDayAs: now) }).min(by: { $0.start < $1.start }) {
            lines.append(first.start <= now ? "Now: \(first.title)" : "First: \(first.title) \u{B7} \(PhoneDay.clock(first.start))")
        }
        if let weather = day.fresh(now) { lines.append(PhoneDay.line(weather, now)) }
        return lines
    }

    /// The day looked back on: what the wearer promised, what was promised to them, what was decided, dates, two lines on the day;
    /// then what the phone knows of tomorrow.
    static func evening(_ day: PhoneDay, today: DayNotes?, now: Date, calendar: Calendar = .current) -> [String] {
        func due(_ when: String) -> String { when.isEmpty ? "" : " (\(when))" }
        var lines: [String] = []
        if let today {
            lines += today.mine.prefix(3).map { "You said: \($0.task)\(due($0.due))" }
            lines += today.others.prefix(2).map { "\($0.who.isEmpty ? "Somebody" : $0.who) said: \($0.task)\(due($0.due))" }
            lines += today.decisions.prefix(2).map { "Decided: \($0)" }
            lines += today.dates.prefix(2).map { $0.when.isEmpty ? $0.what : "\($0.when): \($0.what)" }
            lines += today.gist.prefix(2)
        }
        let midnight = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now)) ?? now + 86_400
        let left = day.reminders.filter { $0["due"]?.string.flatMap(PhoneDay.date).map { $0 < midnight } ?? false }.compactMap { $0["title"]?.string }
        if let first = left.first { lines.append("Still to do: \(first)" + (left.count > 1 ? " (+\(left.count - 1))" : "")) }
        if let next = day.events.filter({ !$0.allDay && $0.start >= midnight }).min(by: { $0.start < $1.start }) {
            lines.append("Tomorrow: \(next.title) \u{B7} \(PhoneDay.clock(next.start))")
        }
        return lines
    }
}
