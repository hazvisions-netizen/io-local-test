import Foundation

/// The ten-second test of the glasses' bone-conduction microphone: the pickup in the frame
/// that hears the wearer's own voice through the head.
///
/// The glasses do it all (`mic_vpu.rs` and `vpu_test.rs` in the firmware): one more second of
/// the usual microphone, then ten of the other one, a row of numbers a second. Lens starts it
/// and asks how it stands until it is over. Nothing heard in those ten seconds reaches Lens.
enum BoneMicTest {
    /// The kind of this request on the diagnostics business.
    static let kind = 35

    /// One second of a microphone, as the glasses measured it.
    struct Row: Sendable, Equatable {
        /// Frames of 20 ms measured (50), and how many of them the glasses' loudness mark took
        /// for the wearer's own speech.
        let frames: Int
        let own: Int
        /// The level and the largest sample, in dB below full scale (0 is as loud as can be).
        let level: Double
        let peak: Double
        /// Times the sound crossed its own middle: high for hiss, low for a hum.
        let crossings: Int
        /// Times the glasses fell behind reading the microphone, and samples that cost.
        let overruns: Int
        let lost: Int
    }

    enum Phase: Int, Sendable {
        case idle, reference, switching, listening, restoring, done, failed
    }

    struct State: Sendable, Equatable {
        /// Which test this is since the glasses started.
        let run: Int
        let phase: Phase
        /// Milliseconds of the bone-conduction microphone measured so far, of 10,000.
        let measuredMillis: Int
        /// Why it failed, and why one just asked for was refused, in the glasses' words.
        let why: String?
        let refused: String?
        /// The usual microphone's second first, then the bone-conduction seconds.
        let rows: [Row]

        var over: Bool { phase == .done || phase == .failed }
    }

    static let rowBytes = 12

    /// Read an answer. `nil` if it is not one.
    static func state(json: Data, data: Data) -> State? {
        guard let object = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
              (object["ok"] as? Int) == 1,
              let run = object["run"] as? Int,
              let phase = (object["st"] as? Int).flatMap(Phase.init(rawValue:)) else { return nil }
        let bytes = [UInt8](data)
        let rows = stride(from: 0, to: bytes.count - rowBytes + 1, by: rowBytes).map { at -> Row in
            func signed(_ offset: Int) -> Int { Int(Int16(bitPattern: UInt16(bytes[at + offset]) | UInt16(bytes[at + offset + 1]) << 8)) }
            func unsigned(_ offset: Int) -> Int { Int(bytes[at + offset]) | Int(bytes[at + offset + 1]) << 8 }
            return Row(
                frames: Int(bytes[at]), own: Int(bytes[at + 1]),
                level: Double(signed(2)) / 10, peak: Double(signed(4)) / 10,
                crossings: unsigned(6), overruns: unsigned(8), lost: unsigned(10))
        }
        return State(
            run: run, phase: phase, measuredMillis: object["t"] as? Int ?? 0,
            why: object["why"] as? String, refused: object["no"] as? String, rows: rows)
    }

    /// Start a test (`go`) or ask how the last one stands. Glasses whose firmware has no such
    /// test do not answer at all; that is said plainly once `patience` has run out.
    static func ask(_ session: GlassesSession, go: Bool, patience: Duration = .seconds(4), kind: Int = kind) async throws -> State {
        let got = try await session.storage([GlassesBackup.Ask(k: kind, j: go ? "{\"go\":1}" : "{}")], patience: patience)
        guard let answer = got.first(where: { $0.kind == kind }),
              let state = state(json: answer.json, data: answer.data) else {
            throw RNLink.Failure("The glasses did not answer. Their firmware does not have this test yet: update the glasses, then try again.")
        }
        return state
    }

    /// A whole test: started, then asked after until it is over. `progress` gets each answer.
    /// Throws with a plain reason if the glasses refuse, do not answer, or never finish.
    static func run(
        _ session: GlassesSession, pause: Duration = .milliseconds(300),
        progress: @Sendable (State) -> Void
    ) async throws -> State {
        let begun = try await ask(session, go: true)
        if let word = begun.refused { throw RNLink.Failure(refusal(word)) }
        progress(begun)
        // About thirteen seconds in all; a minute is far more than it can take.
        let until = ContinuousClock.now + .seconds(60)
        while ContinuousClock.now < until {
            try await Task.sleep(for: pause)
            let now = try await ask(session, go: false)
            guard now.run == begun.run else {
                throw RNLink.Failure("The glasses restarted during the test. They listen through the usual microphone again.")
            }
            progress(now)
            if now.over { return now }
        }
        throw RNLink.Failure("The test did not finish. Read the glasses' log from here to see why.")
    }

    /// Why the glasses would not start a test.
    static func refusal(_ word: String) -> String {
        switch word {
        case "busy": return "A test is already running."
        case "update": return "The glasses are being updated. Try again when that is done."
        case "folded": return "The glasses are folded. Put them on, then try again."
        case "still": return "The glasses are lying still and resting. Put them on, then try again."
        case "closed": return "The glasses are not listening right now. Switch on Listen all day, wait until Lens says it hears through the glasses, then try again."
        default: return "The glasses would not start the test (\(word))."
        }
    }

    /// Why a test that started did not finish. The usual microphone is back either way.
    static func failure(_ word: String?) -> String {
        switch word {
        case "folded", "still": return "The glasses were folded or put down during the test, so it stopped. The usual microphone is back."
        case "update": return "An update began during the test, so it stopped. The usual microphone is back."
        case "paused", "stopped": return "Listening was stopped during the test, so it stopped too. The usual microphone is back."
        case "battery": return "The batteries are empty, so the test stopped."
        case "open": return "The glasses could not open the bone-conduction microphone. Nothing was changed; the usual microphone is back. Their log says where it stopped."
        case "reader", "slow", "short": return "The bone-conduction microphone was opened but gave no sound to measure. The usual microphone is back. Read the glasses' log from here."
        case "restore": return "The test ran, but the glasses could not put everything back afterwards. Read their log from here and restart the glasses."
        default: return "The test stopped (\(word ?? "no reason given")). The usual microphone is back."
        }
    }

    /// What to do right now, for the wearer, while a test runs.
    static func instruction(_ state: State) -> String {
        switch state.phase {
        case .idle, .reference, .switching: return "Getting ready. Wait."
        case .listening:
            // Two halves of five seconds; the seconds left of the one under way.
            let first = state.measuredMillis < 5_000
            let seconds = max(1, ((first ? 5_000 : 10_000) - state.measuredMillis + 999) / 1000)
            return first
                ? "Speak normally. \(seconds) s"
                : "Now stay silent while someone else, or a TV, talks. \(seconds) s"
        case .restoring: return "Putting the usual microphone back."
        case .done, .failed: return "Finished."
        }
    }

    /// The result in a few plain lines: how loud the wearer was and how loud others were on
    /// the bone-conduction microphone, and the usual microphone beside it.
    static func summary(_ rows: [Row]) -> [String] {
        guard rows.count >= 11 else { return [] }
        func mean(_ rows: ArraySlice<Row>) -> Double { rows.map(\.level).reduce(0, +) / Double(rows.count) }
        func said(_ level: Double) -> String { level <= -98.9 ? "nothing at all" : String(format: "%.1f dB", level) }
        let (speaking, others) = (mean(rows[1...5]), mean(rows[6...10]))
        let own = (rows[1...5].map(\.own).reduce(0, +), rows[6...10].map(\.own).reduce(0, +))
        var lines = [
            "While you spoke: \(said(speaking)). While others spoke: \(said(others)).",
            "Marked as your own speech: \(own.0) of 250 frames while you spoke, \(own.1) of 250 while others did.",
            "The usual microphone, just before: \(said(rows[0].level)).",
        ]
        let silent = speaking <= -98.9 && others <= -98.9
        if silent {
            lines.insert("The bone-conduction microphone gave no sound at all. It may not be fitted, or needs something more to switch it on.", at: 0)
        } else if speaking - others >= 10 {
            lines.insert(String(format: "Your voice was %.0f dB louder than the others' on this microphone: it tells your voice apart.", speaking - others), at: 0)
        } else {
            lines.insert(String(format: "Your voice was only %.0f dB louder than the others' on this microphone: it does not tell your voice apart clearly.", speaking - others), at: 0)
        }
        let lost = rows[1...].map(\.lost).reduce(0, +)
        if lost > 0 { lines.append("The glasses lost \(lost) samples while measuring.") }
        return lines
    }
}
