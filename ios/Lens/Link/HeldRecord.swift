import CryptoKit
import Foundation

/// The record the glasses keep of the settings in their battery-powered chips, and how the chips
/// compared with it in this start (diagnostics kind 51, `held.rs` in the firmware). Those chips
/// forget what they were set to when a battery is cut off or runs quite empty. Lens only asks: it
/// never has a new record kept, and nothing is written to the glasses or put back.
enum HeldRecord {
    /// The kind of this request on the diagnostics business.
    static let kind = 51

    /// How it stands in this start, by the glasses' number.
    enum Standing: Int, Sendable {
        case notYet, same, differs, taken, failed
    }

    /// The chips, a bit each as the glasses send them.
    struct Chips: OptionSet, Sendable, Equatable {
        let rawValue: Int
        static let panels = Chips(rawValue: 1), boost = Chips(rawValue: 2), left = Chips(rawValue: 4), right = Chips(rawValue: 8), power = Chips(rawValue: 16)
        static let all = Chips(rawValue: 31)

        /// In the owner's words, one after another.
        var words: String {
            let names: [(Chips, String)] = [
                (.left, "the left battery's charging and protection"), (.right, "the right battery's charging and protection"),
                (.power, "the processor's power supply"), (.panels, "the displays' power supply"), (.boost, "the voltage converter"),
            ]
            return names.filter { contains($0.0) }.map(\.1).formatted(.list(type: .and).locale(Locale(identifier: "en_US")))
        }
    }

    struct State: Sendable, Equatable {
        let standing: Standing
        let differ: Int
        /// Of how many, in which chips, and which chips answered. `nil` from firmware that does not say.
        let compared: Int?
        let chips: Chips?
        let answered: Chips?
        /// The kept record; empty when there is none.
        let record: Data

        /// How the chips compare with what was kept.
        var words: String {
            switch standing {
            case .notYet where record.isEmpty:
                return "Nothing is kept yet. The glasses do it by themselves about three minutes after a start, with the display on."
            case .notYet:
                return "Not compared yet since the glasses started. They do it by themselves about a minute and a half after a start, with the display on."
            case .taken: return "Kept in this start. The glasses compare with it from their next start on."
            case .failed: return "The glasses could not read the chips or their own storage in this start. They try again at the next."
            case .same, .differs:
                let count = compared.map { "\(differ) of \($0) differ" } ?? "\(differ) differ"
                let silent = answered.map { Chips.all.subtracting($0) } ?? []
                return count + (chips.map { $0.isEmpty ? "." : ": " + $0.words + "." } ?? ".")
                    + (silent.isEmpty ? "" : " Not compared, because it did not answer: \(silent.words).")
            }
        }

        /// What the owner is to do, when the settings differ.
        var advice: String? {
            guard standing == .differs else { return nil }
            let batteries = !(chips ?? .all).isDisjoint(with: [.left, .right])
            return "This is expected after the batteries were cut off or ran quite empty: the chips then go back to how they were made. Restart the glasses and look here again after two minutes. \(GlassesRestart.how) If settings still differ, "
                + (batteries ? "charge the glasses only where you can see them, and take them off the charger if they get hot. " : "you can go on using the glasses. ")
                + "If they charge badly or the displays stay dark, keep the glasses' log: its lines that begin [HELD] name each setting. Nothing is put back by itself."
        }
    }

    /// Read an answer. `nil` if it is not one, or the glasses could not look just now.
    static func state(_ answer: GlassesBackup.Answer) -> State? {
        guard answer.kind == kind, let object = try? JSONSerialization.jsonObject(with: answer.json) as? [String: Any], (object["ok"] as? Int) == 1,
              let standing = (object["st"] as? Int).flatMap(Standing.init), let differ = object["diff"] as? Int else { return nil }
        let compared = object["of"] as? Int
        return State(
            standing: standing, differ: differ, compared: compared, chips: (object["in"] as? Int).map(Chips.init),
            answered: (object["read"] as? Int).map(Chips.init), record: answer.data)
    }

    /// Ask how it stands. Glasses without the record do not answer.
    static func ask(_ session: GlassesSession, patience: Duration = .seconds(4)) async throws -> State {
        let got = try await session.storage([GlassesBackup.Ask(k: kind, j: "{}")], patience: patience)
        guard let answer = got.first(where: { $0.kind == kind }) else {
            throw RNLink.Failure("The glasses did not answer. Their firmware may not have this: update the glasses, then try again.")
        }
        guard let state = state(answer) else { throw RNLink.Failure("The glasses are busy with their storage. Open this page again in a minute.") }
        return state
    }

    /// The glasses do not save when a record was kept, so this phone notes when it first saw it.
    struct Seen: Codable, Equatable, Sendable {
        let mark: String
        let at: Date
        /// It was kept in the same start in which it was first seen.
        let fresh: Bool

        var words: String {
            let day = at.formatted(.dateTime.day().month(.wide).year().hour().minute())
            return fresh ? "Kept shortly before \(day)." : "Kept some time before \(day), when this iPhone first saw it. The glasses do not save the date."
        }
    }

    static let seenKey = "glassesHeldRecordSeen"

    /// When this record was kept, as far as this phone knows; nil without one. A new one is noted.
    static func seen(_ state: State, now: Date = .now, defaults: UserDefaults = .standard) -> Seen? {
        guard !state.record.isEmpty else { return nil }
        let mark = SHA256.hash(data: state.record).map { String(format: "%02x", $0) }.joined()
        if let known = defaults.data(forKey: seenKey).flatMap({ try? JSONDecoder().decode(Seen.self, from: $0) }), known.mark == mark { return known }
        let seen = Seen(mark: mark, at: now, fresh: state.standing == .taken)
        defaults.set(try? JSONEncoder().encode(seen), forKey: seenKey)
        return seen
    }
}
