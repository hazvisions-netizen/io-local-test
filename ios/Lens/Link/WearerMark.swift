import Foundation

/// "Mark my own voice" (diagnostics kind 52, `wearer.rs` in the firmware): the glasses open the
/// bone-conduction pickup in the temple beside their microphone while they listen, and mark each
/// 20 ms in which it heard the wearer speak. Its sound stays in the glasses. Off as they come;
/// they keep the switch themselves, and Lens only shows it. The marks come with the sound
/// (`GlassesAudio.Block.bone`). The levels it goes by are in the glasses' own log, as lines that
/// begin `[WEARER]`: one a second for ten minutes after it is switched on, then one a minute.
///
/// Firmware that says `only` measures and does nothing else: it is not proven yet which of the two
/// channels is the microphone, so while the pickup is open no sound goes anywhere, the glasses do
/// not listen, and after ten minutes they switch this off and listen again by themselves.
enum WearerMark {
    /// The kind of this request on the diagnostics business.
    static let kind = 52

    struct State: Sendable, Equatable {
        let on: Bool
        /// The pickup is open now: the glasses are listening with both.
        let open: Bool
        /// Why the glasses do not use it although it is on, or why they switched it off.
        let why: String?
        /// This firmware only measures, and does not listen while it does.
        var only = false

        /// What is said beside the switch before it is used, and while it is on.
        var about: String {
            guard only else { return "Uses the pickup in the temple to tell when you are the one speaking, and costs some battery." }
            return on ? "Measuring. The glasses are NOT listening now: nothing is written down and the wake phrase is not heard. They listen again when you switch this off, or by themselves after ten minutes at most."
                : "For now this is only a measurement for the glasses' log. While it is on the glasses do not listen: nothing is written down. It ends by itself after ten minutes."
        }

        /// What there is to say under the switch, if anything.
        var words: String? {
            switch why {
            case "open": "The glasses could not open the pickup together with the microphone, so they listen without it. Switch this off and on to try again."
            case "full": "The glasses could not keep up with both, so they listen without the pickup. Switch this off and on to try again."
            case "reset": "The glasses restarted with the pickup open, so they switched this off."
            case "time": "The ten minutes of measuring are over. The glasses listen as usual again."
            default: nil
            }
        }
    }

    /// Read an answer. `nil` if it is not one.
    static func state(json: Data) -> State? {
        guard let object = try? JSONSerialization.jsonObject(with: json) as? [String: Any], (object["ok"] as? Int) == 1,
              let on = object["on"] as? Int, let open = object["open"] as? Int else { return nil }
        return State(on: on == 1, open: open == 1, why: object["why"] as? String, only: (object["only"] as? Int) == 1)
    }

    /// Switch it, or with `nil` only ask how it stands. Glasses without it do not answer.
    static func ask(_ session: GlassesSession, on: Bool? = nil, patience: Duration = .seconds(4)) async throws -> State {
        let json = on.map { "{\"on\":\($0 ? 1 : 0)}" } ?? "{}"
        let got = try await session.storage([GlassesBackup.Ask(k: kind, j: json)], patience: patience)
        guard let answer = got.first(where: { $0.kind == kind }), let state = state(json: answer.json) else {
            throw RNLink.Failure("The glasses did not answer. Their firmware may not have this: update the glasses, then try again.")
        }
        return state
    }
}
