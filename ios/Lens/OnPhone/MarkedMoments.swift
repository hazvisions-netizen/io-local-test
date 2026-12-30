import Foundation

/// A moment the wearer marked, with what was being said, as the relay tells of it and as the phone puts it together.
struct MarkedMoment: Codable, Sendable, Equatable, Identifiable {
    struct Words: Codable, Sendable, Equatable { let at: String; let text: String }
    let id: String
    /// ISO 8601.
    let at: String
    /// `tap` or `voice`.
    var from = "tap"
    var note: String?
    var passage: [Words]?

    var date: Date { PhoneDay.date(at) ?? .distantPast }
    /// On a 24-hour clock, as the glasses say it.
    var clock: String {
        let parts = Calendar.current.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0)
    }
    var words: String { (passage ?? []).map(\.text).joined(separator: " ") }
    /// On one line, for sending on.
    var line: String { [clock, note ?? "", words.isEmpty ? "" : "\u{201C}\(words)\u{201D}"].filter { !$0.isEmpty }.joined(separator: " \u{b7} ") }
}

/// The marks this phone has: with no relay, all of them; with one, those it has not taken yet. In one small file.
/// The glasses forget a mark only once it is in there.
final class MarkedMoments: @unchecked Sendable {
    struct Kept: Codable, Sendable, Equatable, Identifiable {
        var id: String
        var at: Date
        var from = "tap"
        var note: String?
        /// Waits to be handed to the relay. Marks made while Lens worked on this phone alone never are.
        var waits = false
    }

    /// The moment is what was said in the two minutes before the mark (relay/marks.mjs says the same).
    static let before = 120.0
    /// A line has the time at which its first word was said, so hardly anything after the mark belongs to it.
    static let after = 5.0
    /// Two taps cannot be made again sooner: it is the same mark, told twice.
    static let same = 2.0
    static let most = 5000
    private static let wordsMost = 1200

    private let lock = NSLock()
    private let file: URL
    private var held: [Kept]?

    init(folder: URL) { file = folder.appendingPathComponent("marked.json") }

    /// Read at the first need: before the first unlock after a restart it cannot be, and is tried again.
    private func list() throws -> [Kept] {
        if let held { return held }
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        let data = try Data(contentsOf: file)
        // Nothing to be done about one that is no list: it is left behind by the next mark.
        let read = (try? JSONDecoder().decode([Kept].self, from: data)) ?? []
        held = read
        return read
    }

    private func save(_ all: [Kept]) throws {
        var folder = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
        try JSONEncoder().encode(all).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        held = all
    }

    /// Returns the mark that is kept: this one, or the same one from before.
    @discardableResult
    func add(_ mark: Kept) throws -> Kept {
        try lock.withLock {
            let all = try list()
            if let same = all.first(where: { $0.id == mark.id || ($0.from == "tap" && mark.from == "tap" && abs($0.at.timeIntervalSince(mark.at)) <= Self.same) }) { return same }
            try save(Array((all + [mark]).sorted { $0.at < $1.at }.suffix(Self.most)))
            return mark
        }
    }

    func remove(_ id: String) throws {
        try lock.withLock {
            let all = try list()
            if all.contains(where: { $0.id == id }) { try save(all.filter { $0.id != id }) }
        }
    }

    /// All but those that wait for the relay, which are nobody's to delete along with the phone's own text.
    func removeAll() throws { try lock.withLock { try save(try list().filter(\.waits)) } }

    func removeAll(from: Date, to: Date) throws { try lock.withLock { try save(try list().filter { $0.waits || $0.at < from || $0.at >= to }) } }

    var waiting: [Kept] { lock.withLock { ((try? list()) ?? []).filter(\.waits) } }

    /// The time of the first and the last one, when there are any.
    func span() throws -> ClosedRange<Date>? {
        try lock.withLock {
            let own = try list().filter { !$0.waits }
            guard let first = own.first, let last = own.last else { return nil }
            return first.at...last.at
        }
    }

    /// Those made in that time, oldest first, with what was being said at each: for a page of a day, or for the
    /// highlights of a meeting. `text` is where the words are, and `phrase` what calls the assistant, so that
    /// "Hey Claude, mark that" is not part of the moment. What was taken for television, radio or a recording is in it only
    /// with `media`, for a page that shows the wearer the moment they asked for; whatever is made of the words goes without.
    func between(_ from: Date, _ to: Date, text: KeptText?, media: Bool = false, phrase: String = WakeWords.usual, rules: BrainRules = .shared) throws -> [MarkedMoment] {
        try between(from, to, phrase, rules) { (try? text?.lines(from: $0, to: $1, media: media)) ?? [] }
    }

    /// Those made during a meeting kept on this phone, with the words of the meeting itself.
    func during(_ meeting: KeptMeeting, now: Date = Date(), phrase: String = WakeWords.usual, rules: BrainRules = .shared) throws -> [MarkedMoment] {
        try between(meeting.started, meeting.ended ?? now, phrase, rules) { from, to in
            meeting.lines.filter { $0.at >= from && $0.at < to }.map { .init(at: $0.at, text: $0.text) }
        }
    }

    private func between(_ from: Date, _ to: Date, _ phrase: String, _ rules: BrainRules, _ said: (Date, Date) -> [KeptText.Line]) throws -> [MarkedMoment] {
        let found = try lock.withLock { try list().filter { !$0.waits && $0.at >= from && $0.at < to } }
        return found.map { Self.shown($0, said($0.at - Self.before, $0.at + Self.after), phrase, rules) }
    }

    static func shown(_ mark: Kept, _ lines: [KeptText.Line] = [], _ phrase: String = WakeWords.usual, _ rules: BrainRules = .shared) -> MarkedMoment {
        var words: [MarkedMoment.Words] = [], room = wordsMost
        for line in lines.reversed() {
            let text = rules.text("withoutMark", .string(line.text), .string(phrase))
            if text.isEmpty { continue }
            if !words.isEmpty, text.count > room { break }
            words.insert(.init(at: PhoneMind.stamp(line.at), text: String(text.suffix(wordsMost))), at: 0)
            room -= text.count
        }
        return MarkedMoment(id: mark.id, at: PhoneMind.stamp(mark.at), from: mark.from, note: mark.note, passage: words)
    }
}
