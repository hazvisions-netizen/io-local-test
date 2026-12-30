import Foundation

/// Writes a meeting up with no relay: with the wearer's own AI key, or, where there is none, with Apple's model on this phone. The rules
/// and the form are the relay's (shared/prompts). A meeting that is too long to be read at once is written up in parts, and the
/// parts are put together.
struct MeetingWriter: Sendable {
    var ai: any AIProvider
    var by: KeptMeeting.Writer
    /// The room of Apple's model. nil for an account.
    var phone: (any OnPhoneModel)?
    var rules = BrainRules.shared
    var terms: [String] = []

    /// Letters of transcript that go to an account at once: some five hours of talk. To one's own server less, as many have little room.
    static let much = 300_000, own = 40_000
    /// The same for Apple's model, to begin with: some seven minutes. It is made less where that does not fit.
    static let little = 6000
    /// Room for what Apple's model writes, in tokens.
    static let room = 1000
    /// Smaller parts than this are not tried.
    static let least = 1000

    var most: Int

    static func account(_ ai: any AIProvider, ownServer: Bool, terms: [String]) -> Self { .init(ai: ai, by: .account, terms: terms, most: ownServer ? own : much) }
    static func apple(_ model: any OnPhoneModel, terms: [String]) -> Self { .init(ai: model, by: .phone, phone: model, terms: terms, most: little) }

    private struct TooLong: Error {}

    /// The write-up. `keep` is told of the parts as they are done, with what they were made from, and gets them back in `meeting`.
    func write(_ meeting: KeptMeeting, keep: @Sendable ([WriteUp], String) async -> Void) async throws -> WriteUp {
        let lines: [JSONValue] = meeting.lines.map { ["at": .string(PhoneMind.stamp($0.at)), "text": .string($0.text), "who": .string($0.mine ? "You (the wearer)" : "")] }
        guard !lines.isEmpty else { return WriteUp() }
        var most = most
        while true {
            do { return try await write(meeting, lines, most, keep) } catch is TooLong {
                most = min(most, Self.letters(lines[...])) / 2
                guard most >= Self.least else { throw AIError(kind: .length, message: "\(by == .phone ? "Apple's model" : "The AI") could not take that much text.") }
                OnPhoneLog.note("meeting: cut into smaller parts")
            }
        }
    }

    private static func letters(_ lines: ArraySlice<JSONValue>) -> Int { lines.reduce(0) { $0 + ($1["text"]?.string?.count ?? 0) + 24 } }

    private func write(_ meeting: KeptMeeting, _ lines: [JSONValue], _ most: Int, _ keep: @Sendable ([WriteUp], String) async -> Void) async throws -> WriteUp {
        let cuts = (rules("meetingParts", .array(lines), .int(most)).array ?? []).compactMap { cut in
            cut[0]?.int.flatMap { from in cut[1]?.int.map { from..<$0 } }
        }
        guard !cuts.isEmpty else { throw AIError(kind: .settings, message: "The rules Lens writes meetings up by are missing.") }
        // Any other line, writer or size, and the parts are others.
        let of = "\(by.rawValue) \(most) \(lines.count) \(Self.letters(lines[...])) \(rules.version)"
        var parts = meeting.partsOf == of ? meeting.parts ?? [] : []
        if parts.count > cuts.count { parts = [] }
        for (at, cut) in cuts.enumerated().dropFirst(parts.count) {
            try Task.checkCancellation()
            let these = JSONValue.array(Array(lines[cut]))
            let material = rules.text("meetingMaterial", these, .time(meeting.started), .int(at + 1), .int(cuts.count))
            let reply = try await ask(rules.text("meetingRules") + known, material, rules("MEETING_FORM"))
            guard let made = WriteUp(rules("meetingOf", reply, these, options)) else { throw Self.garbled }
            parts.append(made)
            if cuts.count > 1 { await keep(parts, of) }
        }
        OnPhoneLog.note("meeting: written up in \(cuts.count) part\(cuts.count == 1 ? "" : "s") by \(by == .phone ? "the phone's model" : "the account")")
        return try await together(parts)
    }

    private static let garbled = AIError(kind: .garbled, message: "The answer could not be read as a write-up.")

    private var options: JSONValue { ["known": .strings(terms), "strict": .bool(by == .phone)] }
    private var known: String { terms.isEmpty ? "" : rules.text("prompt", "terms", ["terms": .string(terms.joined(separator: ", "))]) }

    /// Title, main point and summary of the whole are made from those of the parts; the rest is theirs.
    private func together(_ parts: [WriteUp]) async throws -> WriteUp {
        guard parts.count > 1 else { return parts.first ?? WriteUp() }
        let all = JSONValue.array(parts.map(\.json))
        let lines = rules("partLines", all)
        func merged(_ reply: JSONValue) throws -> WriteUp {
            guard let made = WriteUp(rules("meetingMerged", all, reply, lines, options)) else { throw Self.garbled }
            return made
        }
        guard lines.array?.isEmpty == false else { return try merged(.null) }
        do {
            return try merged(try await ask(rules.text("mergeRules"), rules.text("mergeMaterial", lines), rules("MEETING_TOP")))
        } catch is TooLong {
            // Two halves first, and then those. Two that do not fit are put side by side as they are.
            guard parts.count > 2 else { return try merged(.null) }
            let half = parts.count / 2
            return try await together([try await together(Array(parts[..<half])), try await together(Array(parts[half...]))])
        }
    }

    /// A small model can go on and on with a list.
    private static func bounded(_ form: JSONValue) -> JSONValue {
        let most = ["point": 2, "summary": 5, "decisions": 5, "tasks": 6, "questions": 4, "lines": 4]
        switch form {
        case .array(let all): return .array(all.map(bounded))
        case .object(var fields):
            for (name, one) in fields {
                fields[name] = bounded(one)
                if let count = most[name], one["type"]?.string == "array", case .object(var list) = bounded(one) {
                    list["maxItems"] = .int(count)
                    // Left to itself it leaves the main point out. What it then writes has to be borne out like all else.
                    if name == "point" { list["minItems"] = 1 }
                    fields[name] = .object(list)
                }
            }
            return .object(fields)
        default: return form
        }
    }

    private func ask(_ system: String, _ user: String, _ form: JSONValue) async throws -> JSONValue {
        var request = AIRequest(purpose: .meetings, tier: .smart, system: system, user: user, maxTokens: 8000, schema: form, timeout: .seconds(300), retries: 1)
        if let phone {
            request.maxTokens = Self.room
            request.schema = Self.bounded(form)
            // It says nothing of its room while iOS is short of memory: that is no fault of the text.
            guard phone.context > 0 else { throw AIError(kind: .server, message: "Apple's model is not ready just now.") }
            guard await phone.size(of: request) + Self.room <= phone.context else { throw TooLong() }
        }
        let made: AIReply
        do { made = try await ai.ask(request) } catch let error as AIError where error.kind == .length { throw TooLong() }
        switch made.stop {
        case .max: throw TooLong()
        case .refusal: throw AIError(kind: .blocked, message: "\(by == .phone ? "Apple's model" : "The AI") declined to write this meeting up.")
        default: break
        }
        guard let data = made.data else { throw Self.garbled }
        return data
    }
}
