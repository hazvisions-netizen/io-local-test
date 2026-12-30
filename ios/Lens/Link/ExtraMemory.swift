import Foundation

/// The one test left of the glasses' extra memory, from Maintenance (diagnostics kind 38,
/// `extra_memory.rs` in the firmware): whether the memory keeps its contents while its clock is off.
/// It is made once when its button is pressed and never by itself. The glasses decide whether it may
/// be made and say why when it may not; Lens keeps nothing. What they find is in their own log, as
/// lines that begin `[XMEM]`, where it is called step 5: steps 1 to 4 passed and are gone, and
/// their numbers and `release` are not used again.
enum ExtraMemory {
    /// The kind of this request on the diagnostics business.
    static let kind = 38

    static let title = "Does the memory keep its contents with the clock off?"
    static let explained = "Writes a pattern to 1 MB, lets the clock go for the time chosen, then reads it back. Meanwhile use the glasses, fold them or close Lens as you like: they count only the time the clock is off, and keep the result until they restart. Choose Until I ask to leave it for a night, folded. 30 seconds is weak proof. If the glasses stop responding, hold the crown for 10 seconds."

    /// How long the clock is off, by the number the glasses know it by.
    enum OffTime: Int, CaseIterable, Sendable {
        case halfMinute = 5, tenMinutes, hour, untilAsked

        var title: String {
            switch self {
            case .halfMinute: "30 s"
            case .tenMinutes: "10 min"
            case .hour: "1 h"
            case .untilAsked: "Until I ask"
            }
        }
    }

    /// The number that has the pattern read back now.
    private static let checkNumber = 9

    enum Outcome: Int, Sendable {
        case notMade, going, passed, failed, stopped
    }

    struct State: Sendable, Equatable {
        /// How the test stands, since the glasses started.
        let outcome: Outcome
        /// The pattern lies there now; the seconds the clock was off, so far, and asked for (0:
        /// until asked); the words of 262,144 and the bits that changed.
        let waiting: Bool
        let offSeconds: Int
        let wantSeconds: Int
        let changed: Int
        let flipped: Int
        /// Why it did not come to an end, and the address of a wrong word.
        let why: String?
        let address: String?
        /// Why what was just asked for is refused.
        let refused: String?
    }

    /// Read an answer. `nil` if it is not one. An older firmware's says more, of steps that are gone.
    static func state(json: Data) -> State? {
        guard let object = try? JSONSerialization.jsonObject(with: json) as? [String: Any], (object["ok"] as? Int) == 1,
              let outcome = Outcome(rawValue: object["r5"] as? Int ?? 0) else { return nil }
        let number = { (name: String) in object[name] as? Int ?? 0 }
        return State(
            outcome: outcome, waiting: number("lies") == 1, offSeconds: number("off"), wantSeconds: number("want"),
            changed: number("chg"), flipped: number("flip"), why: object["w5"] as? String, address: object["at"] as? String,
            refused: object["no"] as? String)
    }

    /// Ask how things stand (`{}`), or for something. Glasses without the test do not answer.
    static func ask(_ session: GlassesSession, _ json: String = "{}", patience: Duration = .seconds(4), kind: Int = kind) async throws -> State {
        let got = try await session.storage([GlassesBackup.Ask(k: kind, j: json)], patience: patience)
        guard let answer = got.first(where: { $0.kind == kind }), let state = state(json: answer.json) else {
            throw RNLink.Failure("The glasses did not answer. Their firmware may not have this: update the glasses, then try again.")
        }
        return state
    }

    /// Begin the test, and wait only until its pattern lies in the memory, unless it is over sooner.
    /// The phone's log has it before the glasses are asked, so that it is known should they
    /// never answer again.
    static func test(_ session: GlassesSession, off: OffTime, pause: Duration = .seconds(1), note: @Sendable (String) -> Void) async throws -> State {
        note("extra memory: asking for the test, clock off for \(off.title)")
        return try await follow(session, number: off.rawValue, pause: pause, note: note)
    }

    /// Have the pattern read back now, however long it has lain there.
    static func checkNow(_ session: GlassesSession, pause: Duration = .seconds(1), note: @Sendable (String) -> Void) async throws -> State {
        note("extra memory: asking for the pattern to be read back")
        return try await follow(session, number: checkNumber, pause: pause, note: note)
    }

    private static func follow(_ session: GlassesSession, number: Int, pause: Duration, note: @Sendable (String) -> Void) async throws -> State {
        var state = try await ask(session, "{\"step\":\(number)}")
        if let word = state.refused {
            note("extra memory: refused (\(word))")
            throw RNLink.Failure(number == checkNumber && word == "order" ? "No pattern is waiting in the glasses. They may have restarted; do the test again." : refusal(word))
        }
        // Asked to check, the glasses may take some seconds to begin; folded meanwhile, they go on waiting.
        var looks = 0
        while state.outcome == .going, !(state.waiting && (number != checkNumber || looks >= 15)) {
            looks += 1
            try await Task.sleep(for: pause)
            do {
                state = try await ask(session, patience: .seconds(8))
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                note("extra memory: no answer during the test")
                throw RNLink.Failure("The glasses stopped answering during the test. If the display is dead too, hold the crown for 10 seconds. Once they are back, read their log: the lines that begin [LAST] say how far it got.")
            }
        }
        guard let words = words(state) else {
            note("extra memory: the glasses restarted during the test")
            throw RNLink.Failure("The glasses restarted during the test. Read their log: the lines that begin [LAST] say how far it got.")
        }
        note("extra memory: \(words)")
        return state
    }

    /// How the test came out, in a line; nil when it has not been made.
    static func words(_ state: State) -> String? {
        switch state.outcome {
        case .notMade: return nil
        case .going:
            guard state.waiting else { return "Under way." }
            let soFar = "The pattern is in the memory. The clock has been off for \(time(state.offSeconds))"
            return state.wantSeconds == 0 ? soFar + "; check it whenever you like."
                : soFar + " of \(time(state.wantSeconds)). The glasses then check it by themselves, once they are open."
        case .failed: return "Did not pass: " + reason(state)
        case .stopped: return "Stopped before the end: " + reason(state)
        case .passed:
            return state.changed == 0 ? "Passed: all of 1 MB was still as written after \(time(state.offSeconds)) with the clock off."
                : "Not kept: \(state.changed) of 262144 words (\(state.flipped) bits) changed in \(time(state.offSeconds)) with the clock off."
        }
    }

    private static func time(_ seconds: Int) -> String {
        switch seconds {
        case ..<120: "\(seconds) s"
        case ..<7200: "\(seconds / 60) min"
        default: "\(seconds / 3600) h \(seconds / 60 % 60) min"
        }
    }

    private static func reason(_ state: State) -> String {
        guard let why = state.why else { return "the glasses did not say why." }
        if why == "word", let address = state.address { return "the word at \(address) did not read back." }
        return refusal(why)
    }

    /// The glasses' word for why not, in plain words.
    static func refusal(_ word: String) -> String {
        switch word {
        case "early": "The glasses started less than 75 seconds ago. Try again in a minute."
        case "latch": "A restart now would start RayNeo's firmware, so nothing is tried. Do not restart the glasses."
        case "update": "The glasses are being updated. Try again when that is done."
        case "folded": "The glasses are folded or at rest. Open them and try again."
        case "battery": "A battery is below 20%, or not read yet. Charge the glasses first."
        case "warm": "The batteries are too warm, or have not been read yet. Try again later."
        case "busy": "A test or a check of the memory is still under way."
        // "order" is what an older firmware says for the same.
        case "nothold", "order": "The memory's clock is not being kept on. It is while the Extra memory switch, under On the glasses, is on and says Ready."
        case "silent": "One of the values could not be read."
        case "unclocked": "The memory's controller has no clock, so nothing more is tried."
        case "setup": "The memory is not set up as expected, so nothing more is tried."
        case "plloff": "The memory's clock was off when it had to be on, so the memory was not touched further."
        case "nomark": "The glasses could not save a note first, so the memory was not touched."
        case "word": "A word did not read back."
        default: "The glasses would not (\(word))."
        }
    }
}
