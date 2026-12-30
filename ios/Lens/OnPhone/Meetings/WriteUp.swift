import Foundation

/// A meeting written up, by the relay or on this phone (shared/prompts/rules.mjs, "a meeting written up"): the main point first, and
/// for every line the stretches of the transcript it was taken from.
struct WriteUp: Codable, Sendable, Hashable {
    struct Line: Codable, Sendable, Hashable {
        var text: String
        /// [time of the first line, time of the last], ISO 8601.
        var spans: [[String]]
    }

    struct Job: Codable, Sendable, Hashable {
        /// A name that was heard, "you" for the wearer, or "someone".
        var who: String
        var task: String
        /// By when, in the words that were said.
        var due: String
        /// The same as "2026-03-12T09:00" in local time, or empty.
        var when: String
        var spans: [[String]]
        /// It is in Apple Reminders. Only for those written up on this phone; the relay adds its own.
        var reminded: Bool?

        var yours: Bool { who == "you" }
        var owner: String { who.prefix(1).uppercased() + who.dropFirst() }

        /// `when` as Reminders is given it.
        var date: Date? {
            let form = DateFormatter()
            form.locale = Locale(identifier: "en_US_POSIX")
            form.dateFormat = "yyyy-MM-dd'T'HH:mm"
            return form.date(from: when)
        }
    }

    var title: String?
    var point: [Line] = []
    var summary: [Line] = []
    var decisions: [Line] = []
    var tasks: [Job] = []
    var questions: [Line] = []

    var isEmpty: Bool { point.isEmpty && summary.isEmpty && decisions.isEmpty && tasks.isEmpty && questions.isEmpty }

    init() {}

    /// What a rule gave back.
    init?(_ made: JSONValue) {
        guard made["point"]?.array != nil, let read = try? JSONDecoder().decode(Self.self, from: made.data) else { return nil }
        self = read
    }

    var json: JSONValue { (try? JSONEncoder().encode(self)).flatMap { JSONValue($0) } ?? .null }

    /// Whether something said at `at` lies in one of the stretches.
    static func covers(_ spans: [[String]], _ at: String) -> Bool {
        guard let at = PhoneDay.date(at) else { return false }
        return spans.contains { span in
            guard let from = span.first.flatMap(PhoneDay.date), let to = span.last.flatMap(PhoneDay.date) else { return false }
            return from <= at && at <= to
        }
    }
}
