import Foundation

/// Two things in Maintenance about the glasses' radio (diagnostics kind 37, `radio_try.rs` in
/// the firmware):
///
/// - The reading: the glasses read, and only read, the values their radio and battery chips
///   hold, and write them into their own log as lines that begin `[PROBE]`.
/// - The trials: two of the maker's radio settings, each by itself, used only by the next start
///   of the glasses and only by that one. The choice is the glasses' own and is gone once used;
///   Lens keeps nothing of it.
enum RadioCheck {
    /// The kind of this request on the diagnostics business.
    static let kind = 37

    /// The trials, as the glasses add them up.
    struct Trials: OptionSet, Sendable, Equatable {
        let rawValue: Int
        static let lead = Trials(rawValue: 1)
        static let gain = Trials(rawValue: 2)
    }

    struct State: Sendable, Equatable {
        /// 0 not read since the glasses started, 1 under way, 2 done; and the lines it made.
        let probe: Int
        let lines: Int
        /// What the next start will use, and what this one does.
        let next: Trials
        let now: Trials
        /// Why a restart just asked for was refused, in the glasses' word.
        let refused: String?
    }

    /// Read an answer. `nil` if it is not one.
    static func state(json: Data) -> State? {
        guard let object = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
              (object["ok"] as? Int) == 1, let probe = object["probe"] as? Int,
              let next = object["next"] as? Int, let now = object["now"] as? Int else { return nil }
        return State(
            probe: probe, lines: object["lines"] as? Int ?? 0,
            next: Trials(rawValue: next), now: Trials(rawValue: now), refused: object["no"] as? String)
    }

    /// Ask how things stand (`{}`), or for something. Glasses whose firmware has none of this do
    /// not answer at all; that is said plainly once `patience` has run out.
    static func ask(_ session: GlassesSession, _ json: String = "{}", patience: Duration = .seconds(4), kind: Int = kind) async throws -> State {
        let got = try await session.storage([GlassesBackup.Ask(k: kind, j: json)], patience: patience)
        guard let answer = got.first(where: { $0.kind == kind }), let state = state(json: answer.json) else {
            throw RNLink.Failure("The glasses did not answer. Their firmware does not have this yet: update the glasses, then try again.")
        }
        return state
    }

    /// Choose, or no longer choose, one trial for the next start of the glasses.
    static func choose(_ session: GlassesSession, _ trial: Trials, _ on: Bool) async throws -> State {
        try await ask(session, "{\"\(trial == .lead ? "fc" : "rx")\":\(on ? 1 : 0)}")
    }

    /// Have the glasses read their values, and wait until they have.
    static func read(_ session: GlassesSession, pause: Duration = .milliseconds(300)) async throws -> State {
        var state = try await ask(session, "{\"probe\":1}")
        for _ in 0..<50 {
            if state.probe == 2 { return state }
            // The glasses do not start a reading while an update is being sent to them.
            if state.probe == 0 { throw RNLink.Failure("The glasses are being updated. Try again when that is done.") }
            try await Task.sleep(for: pause)
            state = try await ask(session)
        }
        throw RNLink.Failure("The glasses did not finish. Read their log from here to see why.")
    }

    /// Restart the glasses to use what was chosen. Throws with a plain reason if they will not.
    static func restart(_ session: GlassesSession) async throws -> State {
        let state = try await ask(session, "{\"restart\":1}")
        if let word = state.refused { throw RNLink.Failure(refusal(word)) }
        return state
    }

    static func refusal(_ word: String) -> String {
        switch word {
        case "soon": return "The glasses have not been running for a minute yet. Restarted now they would start their original software. Try again in a minute."
        case "update": return "The glasses are being updated. Try again when that is done."
        case "none": return "No radio trial is chosen, so there is nothing to restart for."
        default: return "The glasses would not restart (\(word))."
        }
    }

    /// How the trials stand, in a line; nil when there is nothing to say.
    static func words(_ state: State) -> String? {
        func named(_ trials: Trials) -> String {
            trials == [.lead, .gain] ? "Both" : trials == .lead ? "The radio timing" : "The receive gain"
        }
        var said: [String] = []
        if !state.now.isEmpty { said.append("\(named(state.now)) of the maker's firmware: in use, or tried, since the glasses last started. The next restart ends it.") }
        if !state.next.isEmpty { said.append("\(named(state.next)) of the maker's firmware: waiting for the next restart, for that one only.") }
        return said.isEmpty ? nil : said.joined(separator: " ")
    }
}
