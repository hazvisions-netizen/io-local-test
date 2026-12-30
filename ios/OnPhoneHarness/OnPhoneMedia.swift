import Foundation

/// Television, radio and songs told from the wearer's life on the phone: the same made-up stretches as the relay's tests
/// (shared/prompts/media-cases.json), the marks beside the kept text, and Apple's classifier on speech and music made here.

private let noon = Date(timeIntervalSince1970: 1_800_000_000)

private func table(_ name: String) throws -> JSONValue {
    guard let made = JSONValue(try Data(contentsOf: URL(fileURLWithPath: "shared/\(name)"))) else { throw Wrong(what: "\(name) cannot be read") }
    return made
}

private extension JSONValue {
    var double: Double? {
        switch self {
        case .int(let value): Double(value)
        case .number(let value): value
        default: nil
        }
    }
}

/// The lines of a case, and which part each is from. There are no voiceprints here, so `voice` is passed over.
private func lines(of parts: [JSONValue]) -> [(line: MediaLine, part: Int)] {
    var (made, at) = ([(line: MediaLine, part: Int)](), noon)
    for (part, one) in parts.enumerated() {
        for _ in 0..<(one["times"]?.int ?? 0) {
            for said in one["lines"]?.array ?? [] {
                let more = said[3] ?? [:], seconds = said[1]?.double ?? 0
                at += more["pause"]?.double ?? 1
                var line = MediaLine(at: at, seconds: seconds, who: .init(rawValue: said[0]?.string ?? "") ?? .unknown, under: more["under"]?.double, song: more["song"]?.double)
                line.loudness = more["db"]?.double.map { $0 + Double((made.count * 7) % 5 - 2) * (one["spread"]?.double ?? 0) / 2 }
                line.read(said[2]?.string ?? "")
                made.append((line, part))
                at += seconds
            }
        }
    }
    return made
}

private func film(_ count: Int, from: Date = noon) -> [MediaLine] {
    (0..<count).map { MediaLine(at: from + Double($0) * 10, seconds: 9, who: .other, under: 0.8) }
}

private struct Scratch {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("lens-media-\(UUID().uuidString)")
    func gone() { try? FileManager.default.removeItem(at: folder) }
}

/// A 16 kHz WAV file as `test.sh` had it spoken.
private func spoken(_ name: String) throws -> [Double] {
    let bytes = [UInt8](try Data(contentsOf: URL(fileURLWithPath: "spoken/\(name).wav")))
    guard let data = Data(bytes).range(of: Data("data".utf8)) else { throw Wrong(what: "no sound in \(name)") }
    return stride(from: data.upperBound + 4, to: bytes.count - 1, by: 2).map { Double(Int16(bitPattern: UInt16(bytes[$0]) | UInt16(bytes[$0 + 1]) << 8)) }
}

/// Four chords over and over, made here.
private func music(_ count: Int) -> [Double] {
    let chords = [[220, 277.18, 329.63], [196, 246.94, 293.66], [174.61, 220, 261.63], [196, 246.94, 329.63]]
    return (0..<count).map { at in
        let time = Double(at) / 16_000
        var sum = 0.0
        for tone in chords[Int(time / 2) % 4] { for part in 1...5 { sum += sin(2 * .pi * tone * Double(part) * time + Double(part)) / Double(part * part) } }
        return sum
    }
}

private func power(_ sound: [Double]) -> Double { (sound.reduce(0) { $0 + $1 * $1 } / Double(max(1, sound.count))).squareRoot() }
private func samples(_ sound: [Double]) -> [Int16] { sound.map { Int16(max(-32_767, min(32_767, $0))) } }

@MainActor func mediaTests() async {
    await test("media: the rule is there, and judges the relay's own made-up stretches the same way") {
        try expect(MediaRule.shared.ready, "media.mjs did not load")
        var tried = 0
        for one in try table("media-cases.json")["cases"]?.array ?? [] {
            // Only the relay has voiceprints.
            let name = one["name"]?.string ?? ""
            if name.contains("by voiceprints") { continue }
            var heard = lines(of: one["parts"]?.array ?? [])
            let ear = MediaEar()
            for (line, _) in heard { _ = ear.take(line) }
            for at in heard.indices { heard[at].line = ear.line(at: heard[at].line.at) ?? heard[at].line }
            // Only the last hour is held.
            let last = heard.last?.line.at ?? noon
            heard = heard.filter { last.timeIntervalSince($0.line.at) <= MediaEar.hour }
            let others = heard.filter { ![.wearer, .named].contains($0.line.who) }
            try same(heard.count { [.wearer, .named].contains($0.line.who) && $0.line.marked }, 0, name)
            let made = MediaVerdict.judge(heard.map(\.line), [:])
            try same(made.stretch, one["want"]?.string == "media", "\(name): \(made.note)")
            if let bounds = one["last"]?.array?.compactMap(\.double) {
                let part = others.filter { $0.part == (one["parts"]?.array?.count ?? 1) - 1 }
                let share = Double(part.count { $0.line.marked }) / Double(max(1, part.count))
                try expect(share >= bounds[0] && share <= bounds[1], "\(name): \(share) of the last part")
            } else if let bounds = one["marked"]?.array?.compactMap(\.double) {
                let share = Double(others.count { $0.line.marked }) / Double(max(1, others.count))
                try expect(share >= bounds[0] && share <= bounds[1], "\(name): \(share) marked")
            }
            tried += 1
        }
        try expect(tried >= 15, "only \(tried) tried")
    }

    await test("media: the marks of the glasses say whose it was, and no word is in what is held") {
        let own = MediaLine.marks("100." + String(repeating: "f", count: 25)), other = MediaLine.marks("100." + String(repeating: "0", count: 25))
        let sound = [Int16](repeating: 1000, count: 32_000)
        let line = MediaLine.heard(sound, own: other, text: "Stay tuned. Welcome back to the show.", at: noon, scene: nil)
        try same(line, MediaLine(at: noon, seconds: 2, who: .other, loudness: -30, cues: [1, 4]))
        try same(MediaLine.heard(sound, own: own, text: "", at: noon, scene: nil).who, .wearer)
        try same(MediaLine.heard(sound, own: MediaLine.marks("nonsense"), text: "", at: noon, scene: nil).who, .unknown)
        try same(SoundScene([(0.9, 0.1), (0.8, 0.6), (0.1, 0.9), (0.0, 0.1)]).query, "50.25.25")
    }

    await test("media: nothing that is heard in a film becomes a card, and a question to the assistant is still answered") {
        Stub.play { body in .json(Say.claude("To do: hide the map")) }
        let ears = OneSentence()
        let mind = PhoneMind(.init(recogniser: { _ in ears }, ai: { PhoneFirst(account: client()) }, translation: PhoneTranslation(), settings: { .init(cards: true) }, day: { .init() },
                                   media: { _, text in !text.contains("bins") }))
        func say(_ text: String) async throws -> JSONValue {
            ears.next(text)
            return try await mind.heard(HeardSentence(number: 0, samples: [Int16](repeating: 1, count: 16_000), began: noon))
        }
        try same(try await say("Hide the map tomorrow."), ["heard": "Hide the map tomorrow.", "card": "", "kind": "", "media": true])
        try same(Stub.asked.count, 0, "something was sent")
        try same(try await say("The bins go out tomorrow.")["card"], "To do: hide the map")
        try expect(!Stub.asked.contains { $0.body.text.contains("the map tomorrow") }, "the film went along")
        try expect(try await say("Hey Claude, how far is the moon?")["pending"] != nil, "not answered")
    }

    await test("media: kept text is marked and left out, one tap puts it right for good, and what is taught stays on this phone") {
        let place = Scratch()
        defer { place.gone() }
        let text = try KeptText(folder: place.folder), file = place.folder.appendingPathComponent("media-learnt.json"), ear = MediaEar(file: file)
        try text.add(.init(at: noon - 600, text: "The plumber comes on Monday."))
        for (number, line) in film(20).enumerated() {
            var line = line
            line.marked = ear.take(line)
            try text.add(.init(at: line.at, text: "The map is gone, \(number).", heard: line))
            try text.judgeMedia(at: line.at, by: ear)
        }
        func all() throws -> [KeptText.Line] { try text.lines(from: .distantPast, to: .distantFuture, media: true) }
        try same(try text.lines(from: .distantPast, to: .distantFuture).map(\.text), ["The plumber comes on Monday."])
        try same(try all().map(\.mark), [.none] + [KeptText.Mark](repeating: .media, count: 20))
        // A moment marked while it ran: shown whole on its page, and with none of it to whatever is made of the words.
        let moments = MarkedMoments(folder: place.folder)
        try moments.add(.init(id: "a", at: try all()[8].at))
        try expect(try moments.between(.distantPast, .distantFuture, text: text, media: true).first?.words.contains("The map is gone, 7.") == true, "not shown")
        try same(try moments.between(.distantPast, .distantFuture, text: text).first?.words, "")
        // From one marked line, the whole run.
        let shown = try all()
        let run = MediaRun.around(7, shown.map { ($0.at, $0.mark.isMedia) })
        try same(run, 1...20)
        try text.setMedia(false, Set(shown[run].map(\.id)), ear)
        try same(try text.lines(from: .distantPast, to: .distantFuture).count, 21)
        // It holds: the next line of the stretch is real, and what was set is not judged again.
        let next = film(21).last!
        try expect(!ear.take(next), "taken for media again")
        try text.add(.init(at: next.at, text: "Run.", heard: next))
        try text.judgeMedia(at: next.at, by: ear)
        try same(try text.lines(from: .distantPast, to: .distantFuture).count, 22)
        try same(ear.taught["worth"]?["music"], .number(0.8))
        try same(MediaEar(file: file).taught, ear.taught)
        try same(try file.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        // The other way, and the text opened afresh.
        try text.setMedia(true, [try all()[0].id], ear)
        try same(try KeptText(folder: place.folder).lines(from: .distantPast, to: noon).count, 0)
        // Deleted text takes its marks along: a new line does not come under an old one's mark.
        try text.deleteAll()
        try text.add(.init(at: noon, text: "A fresh start."))
        try same(try text.lines(from: .distantPast, to: .distantFuture).map(\.text), ["A fresh start."])
    }

    await test("media: one tap on what was not marked is about that line and what follows it, up to a pause or a marked one") {
        let times = [(0, false), (10, false), (20, false), (30, true), (40, true), (400, true), (410, false)].map { (at: noon + Double($0.0), media: $0.1) }
        try same(MediaRun.around(1, times), 1...2)
        try same(MediaRun.around(4, times), 3...4)
        try same(MediaRun.around(5, times), 5...5)
        try same(MediaRun.around(6, times), 6...6)
    }

    await test("media: Apple's classifier finds music under speech, and next to none in speech alone") {
        let voice = try spoken("passage"), chords = music(voice.count)
        let quiet = power(voice) / power(chords) * pow(10, -12.0 / 20)
        guard let alone = await SoundScene.look(samples(voice)), let both = await SoundScene.look(samples(zip(voice, chords).map { $0 + $1 * quiet })),
              let only = await SoundScene.look(samples(chords.map { $0 * 1500 })) else { throw Wrong(what: "no classifier on this Mac") }
        log("     speech alone \(alone.query), with music 12 dB under it \(both.query), music alone \(only.query) (speech.under.song)")
        try expect(alone.speech > 0.95 && alone.under <= 0.1 && alone.song == 0, "speech alone \(alone)")
        try expect(both.under >= 0.8, "music under speech \(both)")
        try expect(only.song >= 0.9 && only.under == 0, "music alone \(only)")
        let short = await SoundScene.look([1, 2, 3])
        try expect(short == nil, "less than a second")
    }
}

/// Hears whatever it was told to hear next.
private final class OneSentence: Recogniser, @unchecked Sendable {
    let longest = 300.0
    private let lock = NSLock()
    private var text = ""
    func next(_ text: String) { lock.withLock { self.text = text } }
    func session(language: String, vocabulary: [String]) async throws -> any RecogniserSession { Session(lock.withLock { text }) }

    private final class Session: RecogniserSession, @unchecked Sendable {
        let results: AsyncThrowingStream<Recognised, any Error>
        private let out: AsyncThrowingStream<Recognised, any Error>.Continuation
        private let text: String
        init(_ text: String) {
            self.text = text
            (results, out) = AsyncThrowingStream<Recognised, any Error>.makeStream()
        }
        func feed(_ pcm: [Int16]) { out.yield(.settled([HeardWord(text: text, start: 0, end: 1, sureness: 1)])) }
        func end() { out.finish() }
        func cancel() { out.finish() }
    }
}
