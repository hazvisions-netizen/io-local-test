import Foundation

/// A question about the past, or words typed to search it, taken apart on the phone: the time it names, the words to look for, and
/// whether it asks for promises or for what was agreed. No model is needed for it. The times, and what counts as a promise, are in
/// English; words are looked for in any language.
struct MemoryQuestion: Sendable, Equatable {
    enum Kind: Sendable, Equatable { case plain, promises, agreements }

    var kind = Kind.plain
    /// What is left to look for once the time and the small words are taken out.
    var words: [String] = []
    /// The days named: from the start of the first to the end of the last. nil when none was.
    var days: Range<Date>?
    /// The part of the day named, in minutes from midnight. It may run past midnight.
    var hours: Range<Int>?

    /// How far back is looked for promises, and for a part of a day, when no day was named.
    static let usualDays = 14

    init(_ text: String, now: Date, calendar: Calendar = .current) {
        let all = Self.words(in: text)
        var reader = Reader(words: all, now: now, calendar: calendar)
        reader.read()
        (days, hours) = (reader.days, reader.hours)
        let has = { (stems: [String]) in all.contains { word in stems.contains { word.hasPrefix($0) } } }
        if has(["promis", "commit"]) || Self.matches("\\b(?:sa(?:id|y)|told \\w+|offered|agreed|supposed|meant|have|need) (?:that )?(?:(?:i|he|she|they|we)(?: would|['\u{2019}]d) \\w+|to \\w+)|\\b(?:i|he|she|they|we) owed?\\b", text) {
            kind = .promises
        } else if has(["agree", "decid", "settl", "arrang"]) {
            kind = .agreements
        }
        let cues = ["promis", "commit", "agree", "decid", "settl", "arrang"]
        var seen = Set<String>()
        for (at, word) in all.enumerated() where !reader.used.contains(at) && !Self.small.contains(word) && (word.count > 1 || word.first?.isNumber == true || KeptText.unspaced(word)) {
            if kind != .plain, cues.contains(where: word.hasPrefix) { continue }
            if seen.insert(word).inserted, words.count < 12 { words.append(word) }
        }
    }

    /// The stretches of time meant, or none when all of it is. `usual` asks for the last two weeks where no day was named.
    func spans(now: Date, calendar: Calendar = .current, usual: Bool = false) -> [Range<Date>] {
        let today = calendar.startOfDay(for: now)
        let end = calendar.date(byAdding: .day, value: 1, to: today) ?? now
        guard let days = days ?? (hours != nil || usual ? (calendar.date(byAdding: .day, value: 1 - Self.usualDays, to: today) ?? today)..<end : nil) else { return [] }
        guard let hours else { return [days] }
        var all: [Range<Date>] = []
        var day = calendar.startOfDay(for: days.lowerBound)
        while day < days.upperBound, all.count < 400 {
            // By the clock on the wall, also on the day the clock is changed.
            func at(_ minutes: Int) -> Date {
                let that = calendar.date(byAdding: .day, value: minutes / 1440, to: day) ?? day
                return calendar.date(bySettingHour: minutes % 1440 / 60, minute: minutes % 60, second: 0, of: that) ?? that.addingTimeInterval(Double(minutes % 1440) * 60)
            }
            let (from, to) = (at(hours.lowerBound), at(hours.upperBound))
            if from < to { all.append(from..<to) }
            day = calendar.date(byAdding: .day, value: 1, to: day) ?? days.upperBound
        }
        return all
    }

    /// How people say that they will do something, and that they are of one mind. As the index has them: "I'll" is "i ll".
    static let promises = ["i ll", "i will", "i promise", "promised", "i m going to", "i m gonna", "let me", "leave it with me", "leave it to me", "count on me", "we ll", "you ll", "i owe", "i said i",
                           "he ll", "she ll", "they ll"]
    static let agreements = ["agreed", "we agree", "i agree", "deal", "decided", "we decide", "settled", "let s", "we ll", "sounds good", "that works", "go with", "fine by me", "works for me", "okay then", "so it s", "split"]
    var phrases: [String] { kind == .promises ? Self.promises : kind == .agreements ? Self.promises + Self.agreements : [] }

    /// Whether a question is about the wearer's own past, by its words alone: for when no model can say.
    static func isPast(_ question: String) -> Bool {
        let who = "(?:i|we|you|he|she|they|me|my|us|our)"
        return matches("^\\W*(?:please )?remind me (?:what|who|when|where|how|why|if|whether|which)\\b", question)
            || matches("\\bdo (?:you|i) remember\\b|^\\W*remember (?:when|what|who|where|how)\\b", question)
            || matches("\\b(?:did|have|had|was|were)\\b(?: \\w+){0,4} (?:say|said|tell|told|agree|agreed|promise|promised|decide|decided|mention|mentioned|talk|talked|discuss|discussed|settle|settled)\\b", question)
                && (matches("\\b\(who)\\b", question) || matches("\\b(?:today|yesterday|last|ago|this morning|\(Reader.weekdays.joined(separator: "|")))\\b", question))
    }

    private static func matches(_ pattern: String, _ text: String) -> Bool { text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil }

    /// The words of a text as the index cuts them, in small letters. Writing without spaces is cut into words by the system.
    static func words(in text: String) -> [String] {
        let text = text.lowercased()
        if KeptText.unspaced(text) {
            var all: [String] = []
            text.enumerateSubstrings(in: text.startIndex..., options: .byWords) { word, _, _, _ in if let word { all.append(word) } }
            return all
        }
        let part = CharacterSet.alphanumerics.union(.nonBaseCharacters)
        // "2026-12-24" and "3:30" stay whole: they are times.
        return text.split { $0 != ":" && $0 != "-" && !$0.unicodeScalars.allSatisfy(part.contains) }.flatMap { piece -> [String] in
            let piece = piece.trimmingCharacters(in: CharacterSet(charactersIn: ":-"))
            if piece.first?.isNumber == true, piece.allSatisfy({ $0.isNumber || $0 == ":" || $0 == "-" }) { return [piece] }
            return piece.split { $0 == ":" || $0 == "-" }.map(String.init)
        }.filter { !$0.isEmpty }
    }

    /// Words that say nothing about what is looked for.
    static let small = Set(("a an and are as at be been but by can could did do does doing done don for from had has have having he her hers him his how i if in into is isn it its just ll me mine my no not of on "
        + "or our ours out over re s she should so some t than that the their them then there these they this those to too up us ve very was wasn we were what whats when where which who whom whose why will with would you your yours "
        + "about again all any anybody anyone anything everything somebody someone something nothing thing things people ask asked claude conversation conversations d discuss discussed ever find get go going gonna got hear heard hey know "
        + "let m meant mention mentioned need offer offered okay owe owed please recall remember remind said say saying says speak spoke supposed talk talked talking tell telling told want wanted went last ago around during since").split(separator: " ").map(String.init))
}

/// Finds the time a question names. It goes through the words once; those it understood are `used`.
private struct Reader {
    let words: [String]
    let now: Date
    let calendar: Calendar
    var used = Set<Int>()
    var days: Range<Date>?
    var hours: Range<Int>?

    static let weekdays = ["sunday", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday"]
    private static let months = ["january", "february", "march", "april", "may", "june", "july", "august", "september", "october", "november", "december"]
    private static let numbers = ["a": 1, "an": 1, "one": 1, "two": 2, "couple": 2, "three": 3, "few": 3, "four": 4, "five": 5, "six": 6, "seven": 7, "eight": 8, "nine": 9, "ten": 10, "eleven": 11, "twelve": 12]
    private static let parts = ["breakfast": 6 * 60..<10 * 60, "morning": 5 * 60..<12 * 60, "noon": 11 * 60 + 30..<13 * 60, "midday": 11 * 60 + 30..<13 * 60, "lunch": 11 * 60 + 30..<14 * 60 + 30, "lunchtime": 11 * 60 + 30..<14 * 60 + 30,
                                "afternoon": 12 * 60..<18 * 60, "evening": 17 * 60..<23 * 60, "dinner": 17 * 60..<22 * 60, "night": 19 * 60..<28 * 60]

    init(words: [String], now: Date, calendar: Calendar) { (self.words, self.now, self.calendar) = (words, now, calendar) }

    private func word(_ at: Int) -> String { words.indices.contains(at) ? words[at] : "" }
    private var today: Date { calendar.startOfDay(for: now) }
    private func day(_ from: Date, _ by: Int) -> Date { calendar.date(byAdding: .day, value: by, to: from) ?? from }
    private func one(_ start: Date) -> Range<Date> { start..<day(start, 1) }
    private func number(_ at: Int) -> Int? { Self.numbers[word(at)] ?? (word(at).count <= 3 ? Int(word(at)) : nil) }
    /// "By Friday" and "about Monday" are what was spoken of, not when it was said.
    private func spokenOf(_ at: Int) -> Bool {
        let before = word(at - 1) == "the" || word(at - 1) == "this" ? word(at - 2) : word(at - 1)
        return ["by", "for", "until", "till", "before", "about", "next", "every", "to"].contains(before)
    }

    mutating func read() {
        for at in words.indices where !used.contains(at) {
            if !spokenOf(at) { readDay(at) }
            if !used.contains(at), !spokenOf(at) || word(at - 1) == "before" { readHour(at) }
        }
        // "Last night" is the evening before, until the small hours.
        if days == nil, hours == Self.parts["night"], words.contains("last") { days = one(day(today, -1)) }
        if days == nil, hours != nil, words.contains("this") { days = one(today) }
    }

    private mutating func take(_ range: Range<Date>, _ from: Int, _ to: Int) {
        // "Since Monday": from then to now.
        let since = word(from - 1) == "since"
        days = since ? range.lowerBound..<day(today, 1) : range
        used.formUnion(from...to)
    }

    private mutating func readDay(_ at: Int) {
        let one_ = word(at), before = word(at - 1)
        switch one_ {
        case "tonight":
            hours = Self.parts["evening"]
            return take(one(today), at, at)
        case "today": return take(one(today), at, at)
        case "yesterday":
            let far = before == "before" && word(at - 2) == "day"
            return take(one(day(today, far ? -2 : -1)), far ? at - 2 : at, at)
        case "day" where word(at + 1) == "before" && word(at + 2) == "yesterday": return take(one(day(today, -2)), at, at + 2)
        case "lately", "recently": return take(day(today, 1 - MemoryQuestion.usualDays)..<day(today, 1), at, at)
        case "weekend":
            let saturday = lastWeekday(7, today: true)
            return take(saturday..<day(saturday, 2), at, at)
        case "week", "month", "year":
            guard ["this", "last", "past"].contains(before) else { return }
            let unit: Calendar.Component = one_ == "week" ? .weekOfYear : one_ == "month" ? .month : .year
            let that = before == "this" ? now : calendar.date(byAdding: unit, value: -1, to: now) ?? now
            if let range = calendar.dateInterval(of: unit, for: that) { take(range.start..<range.end, at, at) }
            return
        case "days", "weeks", "months", "years":
            guard let count = number(at - 1) else { return }
            if word(at + 1) != "ago" {
                guard ["last", "past"].contains(word(at - 2)) else { return }
                let unit: Calendar.Component = one_ == "days" ? .day : one_ == "weeks" ? .weekOfYear : one_ == "months" ? .month : .year
                return take((calendar.date(byAdding: unit, value: -count, to: today) ?? today)..<day(today, 1), at - 1, at)
            }
        default: break
        }
        if word(at + 1) == "ago", let count = number(at - 1) ?? (["day", "week", "month", "year", "hour", "minute"].contains(one_) ? 1 : nil) { return ago(one_, count, at) }
        if let weekday = Self.weekdays.firstIndex(of: one_) ?? Self.weekdays.firstIndex(where: { one_ == $0 + "s" }) {
            return take(one(lastWeekday(weekday + 1, today: false)), at, at)
        }
        if let month = Self.months.firstIndex(of: one_) { return readMonth(month + 1, at) }
        let date = one_.split(separator: "-").compactMap { Int($0) }
        if date.count == 3, date[0] > 1999, let start = calendar.date(from: DateComponents(year: date[0], month: date[1], day: date[2])) { return take(one(start), at, at) }
        // "The nineteenth" is left alone; "the 19th" is a day of this month or the one before.
        if before == "the", let number = ordinal(one_), !Self.months.contains(word(at + 1)), !(word(at + 1) == "of") {
            for back in 0...2 {
                guard let month = calendar.date(byAdding: .month, value: -back, to: now), let start = calendar.date(from: DateComponents(year: calendar.component(.year, from: month), month: calendar.component(.month, from: month), day: number)),
                      calendar.component(.day, from: start) == number, start <= now else { continue }
                return take(one(start), at, at)
            }
        }
    }

    private func ordinal(_ word: String) -> Int? {
        guard ["st", "nd", "rd", "th"].contains(where: word.hasSuffix), let number = Int(word.dropLast(2)), (1...31).contains(number) else { return nil }
        return number
    }

    private mutating func ago(_ unit: String, _ count: Int, _ at: Int) {
        let from = number(at - 1) == nil ? at : at - 1
        switch unit.hasSuffix("s") ? String(unit.dropLast()) : unit {
        case "day": take(one(day(today, -count)), from, at + 1)
        // Nobody means the very day by it.
        case "week": take(day(today, -7 * count - 3)..<day(today, -7 * count + 4), from, at + 1)
        case "month": if let range = calendar.date(byAdding: .month, value: -count, to: now).flatMap({ calendar.dateInterval(of: .month, for: $0) }) { take(range.start..<range.end, from, at + 1) }
        case "year": if let range = calendar.date(byAdding: .year, value: -count, to: now).flatMap({ calendar.dateInterval(of: .year, for: $0) }) { take(range.start..<range.end, from, at + 1) }
        case "hour": take(now.addingTimeInterval(Double(-count) * 3600 - 1800)..<now.addingTimeInterval(Double(-count) * 3600 + 1800), from, at + 1)
        case "minute": take(now.addingTimeInterval(Double(-count) * 60 - 600)..<now, from, at + 1)
        default: break
        }
    }

    private mutating func readMonth(_ month: Int, _ at: Int) {
        func number(_ word: String) -> Int? { ordinal(word) ?? Int(word).flatMap { (1...31).contains($0) ? $0 : nil } }
        let after = number(word(at + 1)), before = number(word(at - 1)) ?? (word(at - 1) == "of" ? number(word(at - 2)) : nil)
        // "May" and "march" are other words as well.
        guard after != nil || before != nil || ["in", "last", "since", "during", "early", "late"].contains(word(at - 1)) else { return }
        for back in 0...1 {
            let year = calendar.component(.year, from: now) - back
            guard let start = calendar.date(from: DateComponents(year: year, month: month, day: after ?? before ?? 1)), start <= now else { continue }
            if let number = after ?? before {
                guard calendar.component(.day, from: start) == number else { return }
                return take(one(start), after != nil ? at : word(at - 1) == "of" ? at - 2 : at - 1, after != nil ? at + 1 : at)
            }
            guard let range = calendar.dateInterval(of: .month, for: start) else { return }
            return take(range.start..<range.end, at, at)
        }
    }

    /// The last one before today, or today itself where that is meant.
    private func lastWeekday(_ wanted: Int, today counts: Bool) -> Date {
        let back = (calendar.component(.weekday, from: now) - wanted + 7) % 7
        return day(today, -(back == 0 && !counts ? 7 : back))
    }

    private mutating func readHour(_ at: Int) {
        if let part = Self.parts[word(at)] {
            // "At lunch" and "yesterday evening" are times; "who pays for lunch" and "lunch with Ann" may be, and are looked for as well.
            let meals = ["lunch", "dinner", "breakfast"].contains(word(at))
            if meals, !["at", "during", "over"].contains(word(at - 1)), !["at", "during", "over"].contains(word(at - 2)), days == nil { return }
            hours = part
            used.insert(at)
            return
        }
        guard ["at", "around", "after", "before"].contains(word(at - 1)) || ["am", "pm"].contains(word(at + 1)) || word(at).hasSuffix("am") || word(at).hasSuffix("pm") else { return }
        var text = word(at), half = word(at + 1)
        for end in ["am", "pm"] where text.hasSuffix(end) { (text, half) = (String(text.dropLast(2)), end) }
        let clock = text.split(separator: ":").compactMap { Int($0) }
        guard let hour = clock.first ?? Self.numbers[text], (0...23).contains(hour), clock.count < 2 || (0...59).contains(clock[1]), !["days", "weeks", "months"].contains(word(at + 1)) else { return }
        // With neither said, from one to seven is after noon.
        let late = half == "pm" || (half != "am" && (1...7).contains(hour))
        let minute = (hour % 12 == 0 && half == "am" ? 0 : hour < 12 && late ? hour + 12 : hour) * 60 + (clock.count > 1 ? clock[1] : 0)
        switch word(at - 1) {
        case "after": hours = minute..<1440
        case "before": hours = 0..<minute
        default: hours = max(0, minute - 45)..<minute + 60
        }
        used.insert(at)
        if ["am", "pm"].contains(word(at + 1)) { used.insert(at + 1) }
    }
}
