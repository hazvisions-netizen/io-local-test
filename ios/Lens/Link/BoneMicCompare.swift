import Foundation

/// The ten-second test that sets the glasses' bone-conduction microphone beside their left
/// one: both open at once, measured over the same moments.
///
/// The glasses do it all (`mic_vpu2.rs` and `vpu2_test.rs` in the firmware). Lens starts it
/// and asks how it stands until it is over. Nothing heard in those ten seconds reaches Lens:
/// only numbers do.
enum BoneMicCompare {
    /// The kind of this request on the diagnostics business.
    static let kind = 36

    /// One second of the two microphones, as the glasses measured it. Levels are in dB below
    /// full scale (0 is as loud as can be).
    struct Second: Sendable, Equatable {
        /// Frames of 20 ms measured (50); how many the loudness rule that listening uses took
        /// for the wearer's own speech; and how many the trial rule did.
        let frames: Int
        let loud: Int
        let trial: Int
        /// How alike the two loudness curves were: 100 the same shape, 0 nothing in common.
        let alike: Int
        let left: Double
        let leftPeak: Double
        let bone: Double
        let bonePeak: Double
        /// How much of the bone-conduction sound lies between about 100 and 1000 Hz, in dB
        /// (0 is all of it).
        let band: Double
        /// Times the glasses fell behind reading the microphones, and what that cost.
        let overruns: Int
        let lost: Int

        /// The bone-conduction level against the left microphone's, in dB.
        var ratio: Double { bone - left }
    }

    /// A fifth of a second, in whole dB; the two rules' marks are out of ten frames.
    struct Point: Sendable, Equatable {
        let left: Int
        let bone: Int
        let band: Int
        let alike: Int
        let loud: Int
        let trial: Int
    }

    struct State: Sendable, Equatable {
        /// Which test this is since the glasses started.
        let run: Int
        let phase: BoneMicTest.Phase
        /// Milliseconds measured so far, of 10,000. Above 0 only once both microphones are open.
        let measuredMillis: Int
        /// Why it failed, and why one just asked for was refused, in the glasses' words.
        let why: String?
        let refused: String?
        /// The trial rule's numbers: dB the band must be over its quiet level, dB the
        /// bone-conduction level may be under the left one, frames it holds; and the quiet
        /// level the glasses found.
        let bandOverFloor: Double
        let ratioAtLeast: Double
        let holdFrames: Int
        let floor: Double
        let seconds: [Second]
        let points: [Point]
        /// The glasses' three gain words (codec 0x084, 0x088, 0x0B4) before the 12 dB gain was
        /// put on after the first second, while it was on, and after it was taken off again.
        /// Empty if the gain was not put on.
        let gain: [UInt32]

        var over: Bool { phase == .done || phase == .failed }
    }

    static let secondBytes = 18
    static let pointBytes = 5

    /// Read an answer. `nil` if it is not one.
    static func state(json: Data, data: Data) -> State? {
        guard let object = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
              (object["ok"] as? Int) == 1,
              let run = object["run"] as? Int,
              let phase = (object["st"] as? Int).flatMap(BoneMicTest.Phase.init(rawValue:)),
              let n = object["n"] as? Int, let m = object["m"] as? Int,
              n >= 0, m >= 0 else { return nil }
        let bytes = [UInt8](data)
        guard bytes.count >= n * secondBytes + m * pointBytes else { return nil }
        let seconds = (0..<n).map { row -> Second in
            let at = row * secondBytes
            func signed(_ offset: Int) -> Double { Double(Int16(bitPattern: UInt16(bytes[at + offset]) | UInt16(bytes[at + offset + 1]) << 8)) / 10 }
            func unsigned(_ offset: Int) -> Int { Int(bytes[at + offset]) | Int(bytes[at + offset + 1]) << 8 }
            return Second(
                frames: Int(bytes[at]), loud: Int(bytes[at + 1]), trial: Int(bytes[at + 2]),
                alike: Int(Int8(bitPattern: bytes[at + 3])),
                left: signed(4), leftPeak: signed(6), bone: signed(8), bonePeak: signed(10), band: signed(12),
                overruns: unsigned(14), lost: unsigned(16))
        }
        let points = (0..<m).map { row -> Point in
            let at = n * secondBytes + row * pointBytes
            func signed(_ offset: Int) -> Int { Int(Int8(bitPattern: bytes[at + offset])) }
            return Point(
                left: signed(0), bone: signed(1), band: signed(2), alike: signed(3),
                loud: Int(bytes[at + 4] >> 4), trial: Int(bytes[at + 4] & 0xF))
        }
        let gainAt = n * secondBytes + m * pointBytes
        let gain: [UInt32] = (object["g"] as? Int) == 1 && bytes.count >= gainAt + 36
            ? (0..<9).map { word in (0..<4).reduce(UInt32(0)) { $0 | UInt32(bytes[gainAt + 4 * word + $1]) << (8 * UInt32($1)) } }
            : []
        let rule = object["thr"] as? [Int] ?? []
        return State(
            run: run, phase: phase, measuredMillis: object["t"] as? Int ?? 0,
            why: object["why"] as? String, refused: object["no"] as? String,
            bandOverFloor: Double(rule.count > 0 ? rule[0] : 0) / 10,
            ratioAtLeast: Double(rule.count > 1 ? rule[1] : 0) / 10,
            holdFrames: rule.count > 2 ? rule[2] : 0,
            floor: Double(object["fl"] as? Int ?? -990) / 10,
            seconds: seconds, points: points, gain: gain)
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
        _ session: GlassesSession, pause: Duration = .milliseconds(250),
        progress: @Sendable (State) -> Void
    ) async throws -> State {
        let begun = try await ask(session, go: true)
        if let word = begun.refused { throw RNLink.Failure(BoneMicTest.refusal(word)) }
        progress(begun)
        // About twelve seconds in all; a minute is far more than it can take.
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

    /// Why a test that started did not finish. The usual microphone is back either way.
    static func failure(_ word: String?) -> String {
        switch word {
        case "open": return "The glasses could not open the two microphones together. Nothing was changed; the usual microphone is back. Their log says where it stopped."
        case "reader", "slow", "short": return "The two microphones were opened but gave no sound to measure. The usual microphone is back. Read the glasses' log from here."
        default: return BoneMicTest.failure(word)
        }
    }

    /// What to do right now, for the wearer. The seconds count down from the moment the
    /// glasses say both microphones are open, not from the press of the button.
    static func instruction(_ state: State?) -> String {
        guard let state else { return "Asking the glasses. Keep the glasses on and do not touch them." }
        switch state.phase {
        case .idle, .reference, .switching:
            return "Getting ready. Keep the glasses on and do not touch them."
        case .listening:
            let first = state.measuredMillis < 5_000
            let seconds = max(1, ((first ? 5_000 : 10_000) - state.measuredMillis + 999) / 1000)
            return first
                ? "Keep the glasses on and do not touch them. Speak normally for 5 seconds. \(seconds) s"
                : "Now stay silent. Let a TV, music or another person make sound for 5 seconds. \(seconds) s"
        case .restoring: return "Putting the usual microphone back."
        case .done, .failed: return "Finished."
        }
    }

    /// One second as a line of the table.
    static func line(_ at: Int, _ second: Second) -> String {
        String(format: "%2d  L %6.1f  B %6.1f  B-L %6.1f  band %5.1f  alike %4d  loud %2d  trial %2d%@",
               at + 1, second.left, second.bone, second.ratio, second.band, second.alike, second.loud, second.trial,
               second.overruns > 0 || second.lost > 0 ? "  lost \(second.lost)" : "")
    }

    /// The result in a few plain lines: the two halves set side by side.
    static func summary(_ state: State) -> [String] {
        let seconds = state.seconds
        guard seconds.count >= 10 else { return [] }
        func mean(_ rows: ArraySlice<Second>, _ value: (Second) -> Double) -> Double { rows.map(value).reduce(0, +) / Double(rows.count) }
        func marks(_ rows: ArraySlice<Second>, _ value: (Second) -> Int) -> Int { rows.map(value).reduce(0, +) }
        // The first second is as the microphones come; from the second on both have the
        // glasses' 12 dB gain, so the first is left out of what is set side by side.
        let (you, others) = (state.gain.isEmpty ? seconds[0...4] : seconds[1...4], seconds[5...9])
        let frames = you.count * 50
        var lines = [
            String(format: "While you spoke: left %.1f dB, bone conduction %.1f dB (%.1f dB apart).",
                   mean(you, \.left), mean(you, \.bone), mean(you, \.ratio)),
            String(format: "While others made sound: left %.1f dB, bone conduction %.1f dB (%.1f dB apart).",
                   mean(others, \.left), mean(others, \.bone), mean(others, \.ratio)),
            "Marked as your own voice by the trial rule: \(marks(you, \.trial)) of \(frames) frames while you spoke, \(marks(others, \.trial)) of 250 while others did.",
            "By the loudness rule used today: \(marks(you, \.loud)) of \(frames) while you spoke, \(marks(others, \.loud)) of 250 while others did.",
            String(format: "Trial rule: band at least %.1f dB over its quiet level (found at %.1f dB), bone conduction no more than %.1f dB under the left microphone, held for %d frames.",
                   state.bandOverFloor, state.floor, -state.ratioAtLeast, state.holdFrames),
        ]
        if state.gain.count == 9 {
            func words(_ from: Int) -> String { state.gain[from..<from + 3].map { String(format: "%08X", $0) }.joined(separator: " ") }
            lines.append(String(format: "Second 1 is without the 12 dB gain (left %.1f dB, bone conduction %.1f dB); seconds 2 to 10 are with it, on both microphones.",
                                seconds[0].left, seconds[0].bone))
            lines.append("Gain words 084 088 0B4: before \(words(0)), during \(words(3)), after \(words(6)).")
            if Array(state.gain[0..<3]) != Array(state.gain[6..<9]) {
                lines.append("The gain words did not go back as they were. Restart the glasses.")
            }
        } else {
            lines.append("The 12 dB gain was not put on: every second is as the microphones come.")
        }
        if seconds.allSatisfy({ $0.bone <= -98.9 }) {
            lines.insert("The bone-conduction microphone gave no sound at all in this test.", at: 0)
        }
        let lost = seconds.map(\.lost).reduce(0, +)
        if lost > 0 { lines.append("The glasses fell behind reading the two microphones: \(lost) moments of sound were lost, so the numbers are less sure.") }
        return lines
    }
}
