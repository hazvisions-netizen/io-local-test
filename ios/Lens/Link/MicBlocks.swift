import Foundation

/// A trial (diagnostics kind 60, `mic_blocks.rs` in the firmware): the glasses collect the
/// microphone's sound in blocks with their DMA unit, in place of waking for it eight thousand times a
/// second. Kept by the glasses until they next start; off after every start, and Lens does not
/// switch it on again by itself. If it does not work the glasses go on listening as before and
/// switch it off.
enum MicBlocks {
    static let kind = 60

    struct State: Sendable, Equatable {
        let on: Bool
        /// The sound is being collected that way now.
        let reads: Bool
        let why: String?

        /// What there is to say under the switch, if anything.
        var words: String? {
            switch why {
            case nil: on ? (reads ? "In use." : "Taken up while the glasses listen.") : nil
            case "two": "Not used while “Mark my own voice” is on."
            case "stopped": "It stopped, so the glasses switched it off and listen as before."
            case "reset": "The glasses restarted while it was on, so it is off."
            case "restart": "Not until the glasses next start. \(GlassesRestart.how)"
            case let why?: "It did not work (\(why)), so the glasses switched it off and listen as before."
            }
        }
    }

    /// Read an answer. `nil` if it is not one.
    static func state(json: Data) -> State? {
        guard let object = try? JSONSerialization.jsonObject(with: json) as? [String: Any], (object["ok"] as? Int) == 1,
              let on = object["on"] as? Int, let reads = object["reads"] as? Int else { return nil }
        return State(on: on == 1, reads: reads == 1, why: object["why"] as? String)
    }

    /// Switch it, or with `nil` only ask how it stands. Glasses without it do not answer, and
    /// nothing else is asked of them meanwhile: only asking waits a second and no longer.
    static func ask(_ session: GlassesSession, on: Bool? = nil) async throws -> State {
        let json = on.map { "{\"on\":\($0 ? 1 : 0)}" } ?? "{}"
        let got = try await session.storage([GlassesBackup.Ask(k: kind, j: json)], patience: on == nil ? .seconds(1) : .seconds(4))
        guard let answer = got.first(where: { $0.kind == kind }), let state = state(json: answer.json) else {
            throw RNLink.Failure("The glasses did not answer. Their firmware may not have this: update the glasses, then try again.")
        }
        return state
    }
}
