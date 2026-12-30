import Foundation

/// Television, radio, podcasts and songs against the wearer's own life: shared/prompts/media.mjs, the rule the relay uses, run
/// here (as `BrainRules` runs the others). What it goes by and what each sign is worth is written there.
enum MediaRule {
    static let shared: BrainRules = {
        let script = Bundle.main.url(forResource: "media", withExtension: "mjs").flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
        // It is asked in the same way as the other rules, and needs no prompts.
        return BrainRules(script: script.isEmpty ? "" : script + "\nglobalThis.GlassesRules = { call: GlassesMedia.call, load() {} };", prompts: "{}", version: "media")
    }()

    /// Whether a question is about something watched or listened to.
    static func asked(_ question: String) -> Bool { shared("asksMedia", .string(question)).bool }
}

/// One line as the rule takes it. No word of it is in here: only which kinds of presenter's phrase were.
struct MediaLine: Sendable, Equatable {
    enum Who: String, Sendable { case wearer, named, other, unknown = "" }
    enum Said: String, Sendable { case real, media }

    var at: Date
    var seconds: Double
    var who = Who.unknown
    var loudness: Double?
    var under: Double?
    var song: Double?
    var cues: [Int] = []
    var marked = false
    /// What the wearer said it was.
    var said: Said?

    var json: JSONValue {
        var made: [String: JSONValue] = ["at": .time(at), "s": .number(seconds), "who": .string(who.rawValue), "cues": .array(cues.map(JSONValue.int)), "marked": .bool(marked)]
        if let loudness { made["db"] = .number(loudness) }
        if let under { made["under"] = .number(under) }
        if let song { made["song"] = .number(song) }
        if let said { made["set"] = .string(said.rawValue) }
        return .object(made)
    }

    /// What there is to say of a sound and its words. `own` is which 20 ms of it were loud enough to be the wearer's.
    static func heard(_ samples: [Int16], own: [Bool]?, text: String, at: Date, scene: SoundScene?) -> MediaLine {
        var line = MediaLine(at: at, seconds: Double(samples.count) / Double(SilenceGate.rate))
        if let own {
            line.who = switch BrainRules.shared.text("ownVerdict", ["frames": .int(own.count), "own": .int(own.count { $0 })]) {
            case "wearer": .wearer
            case "other": .other
            default: .unknown
            }
        }
        // The loudest 0.4 s, as relay/loudness.mjs has it.
        let step = 6400
        let loudest = stride(from: 0, to: samples.count, by: step).map { from in
            let part = samples[from..<min(from + step, samples.count)]
            return part.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(part.count)
        }.max() ?? 0
        if loudest > 0 { line.loudness = (10 * log10(loudest / (32768 * 32768))).rounded() }
        (line.under, line.song) = (scene?.under, scene?.song)
        line.read(text)
        return line
    }

    /// Takes from the words what the rule goes by.
    mutating func read(_ text: String) {
        cues = MediaRule.shared("cues", .string(text)).array?.compactMap(\.int) ?? []
        if MediaRule.shared("noted", .string(text)).bool { under = 1 }
        if MediaRule.shared("sung", .string(text)).bool { song = 1 }
    }

    /// The glasses' marks, "<20 ms pieces>.<a bit each, in hex>", as `PhoneMind.share` counts them.
    static func marks(_ text: String?) -> [Bool]? {
        guard let text, let share = PhoneMind.share(text) else { return nil }
        return (0..<share.frames).map { $0 < share.own }
    }
}

/// What the rule made of the newest of some lines.
struct MediaVerdict: Sendable, Equatable {
    /// The newest line is media: nothing is to come of it.
    var line = false
    /// The stretch that is going on is.
    var stretch = false
    /// The places of the lines to be marked now, and of those not to be any more.
    var mark: [Int] = [], clear: [Int] = []
    /// For the log: points and what for, never words.
    var note = ""

    static func judge(_ lines: [MediaLine], _ learnt: JSONValue) -> MediaVerdict {
        let made = MediaRule.shared("judge", .array(lines.map(\.json)), learnt)
        guard !made.isNothing else { return .init() }
        func places(_ name: String) -> [Int] { made[name]?.array?.compactMap(\.int).filter(lines.indices.contains) ?? [] }
        return .init(line: made["line"]?.bool ?? false, stretch: made["verdict"]?.string == "media", mark: places("mark"), clear: places("clear"),
                     note: MediaRule.shared.text("said", made, .int(lines.count)))
    }
}

/// Tells media from life as it is heard, and keeps what the wearer's corrections taught: how much each sign counts, as numbers in
/// a file on this phone that is in no backup. The lines of the last hour are in memory only, without their words.
final class MediaEar: @unchecked Sendable {
    static let hour = 3600.0

    private let lock = NSLock()
    private let file: URL?
    private var learnt: JSONValue
    private var lines: [MediaLine] = []
    private var going = false

    init(file: URL? = nil) {
        self.file = file
        learnt = file.flatMap { try? Data(contentsOf: $0) }.flatMap { JSONValue($0) } ?? [:]
    }

    var taught: JSONValue { lock.withLock { learnt } }

    /// A line just heard: whether it is media.
    func take(_ line: MediaLine) -> Bool {
        lock.withLock {
            lines = lines.filter { line.at.timeIntervalSince($0.at) <= Self.hour } + [line]
            let made = MediaVerdict.judge(lines, learnt)
            for at in made.mark { lines[at].marked = true }
            for at in made.clear { lines[at].marked = false }
            if made.stretch != going { OnPhoneLog.note(made.note) }
            going = made.stretch
            return made.line
        }
    }

    /// The line that began then, as it was judged.
    func line(at: Date) -> MediaLine? { lock.withLock { lines.last { $0.at == at } } }

    /// Forgets what was heard, not what was learnt.
    func forget() { lock.withLock { (lines, going) = ([], false) } }

    /// The wearer said that these were real, or were not: `chosen` are places in `heard`, the hour up to the last of them.
    func correct(_ heard: [MediaLine], _ chosen: [Int], _ said: MediaLine.Said) {
        lock.withLock {
            let made = MediaRule.shared("learn", learnt, .array(heard.map(\.json)), .array(chosen.map(JSONValue.int)), .string(said.rawValue))
            if made.object != nil {
                learnt = made
                if let file {
                    try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try? made.data.write(to: file, options: .atomic)
                    var (url, values) = (file, URLResourceValues())
                    values.isExcludedFromBackup = true
                    try? url.setResourceValues(values)
                }
            }
            let times = Set(chosen.map { heard[$0].at })
            for at in lines.indices where times.contains(lines[at].at) { (lines[at].marked, lines[at].said) = (said == .media, said) }
        }
        OnPhoneLog.note("media: the wearer says \(chosen.count) lines were \(said.rawValue)")
    }
}
