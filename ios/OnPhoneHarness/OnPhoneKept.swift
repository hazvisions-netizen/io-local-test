import Foundation

/// Sound the glasses kept while the phone was away, without a relay: order, breaking off, live sound first, the battery, and a
/// phone that cannot turn speech into text. The glasses and the recogniser are played; the text is kept in a real file.

private let noon = Date(timeIntervalSince1970: 1_800_000_000)

/// Glasses that hold stretches, and forget one only when told.
private actor Glasses: KeptSource {
    private(set) var held: [KeptStretch]
    private(set) var fetched = 0
    private let text: KeptText
    var linkLost = false

    init(_ held: [KeptStretch], _ text: KeptText) { (self.held, self.text) = (held, text) }

    func next() async throws -> KeptStretch? {
        if linkLost { throw KeptLinkLost() }
        fetched += 1
        while let first = held.first, try text.isDone(first.start, first.blocks.lowerBound) { held.removeFirst() }
        return held.first
    }

    func letGo(_ stretch: KeptStretch) async throws {
        if linkLost { throw KeptLinkLost() }
        held.removeAll { $0 == stretch }
    }

    func lose(_ lost: Bool) { linkLost = lost }
    var amount: KeptAmount { get throws { if linkLost { throw KeptLinkLost() }; return KeptAmount(seconds: held.reduce(0) { $0 + $1.seconds }, full: 0.1) } }
}

private struct KeptLinkLost: Error {}

/// Says "one", "two" by the first sample of what it is given, which it notes.
private final class Hearer: Recogniser, @unchecked Sendable {
    let longest = 300.0
    private let lock = NSLock()
    private var all: [Int] = []
    private var stops = 0
    /// Never gets to the end of these by itself, the first time.
    var hangs: Set<Int> = []
    var fails = false
    var deaf = false
    var heard: [Int] { lock.withLock { all } }
    var cancelled: Int { lock.withLock { stops } }

    func session(language: String, vocabulary: [String]) async throws -> any RecogniserSession { Session(self) }

    private final class Session: RecogniserSession, @unchecked Sendable {
        let results: AsyncThrowingStream<Recognised, any Error>
        private let out: AsyncThrowingStream<Recognised, any Error>.Continuation
        private let owner: Hearer
        private var hanging = false
        init(_ owner: Hearer) {
            self.owner = owner
            (results, out) = AsyncThrowingStream<Recognised, any Error>.makeStream()
        }
        func feed(_ pcm: [Int16]) {
            let which = Int(pcm.first ?? 0)
            hanging = owner.lock.withLock {
                owner.all.append(which)
                return owner.hangs.remove(which) != nil
            }
            if !hanging, !owner.deaf, !owner.fails {
                out.yield(.settled([HeardWord(text: "said", start: 1, end: 1.5), HeardWord(text: " \(which).", start: 1.6, end: 2), HeardWord(text: " And more", start: 5, end: 6)]))
            }
        }
        func end() {
            if owner.fails { return out.finish(throwing: SpeechFailure.recogniser("test 1")) }
            if !hanging { out.finish() }
        }
        func cancel() {
            owner.lock.withLock { owner.stops += 1 }
            out.finish()
        }
    }
}

private final class World: @unchecked Sendable {
    private let lock = NSLock()
    private var values = (charging: false, locked: false, listening: true, now: noon + 86_400)
    private var states: [KeptState] = []
    var charging: Bool { get { lock.withLock { values.charging } } set { lock.withLock { values.charging = newValue } } }
    var locked: Bool { get { lock.withLock { values.locked } } set { lock.withLock { values.locked = newValue } } }
    var listening: Bool { get { lock.withLock { values.listening } } set { lock.withLock { values.listening = newValue } } }
    var now: Date { lock.withLock { values.now } }
    func pass(_ seconds: Double) { lock.withLock { values.now += seconds } }
    func told(_ state: KeptState) { lock.withLock { states.append(state) } }
}

private struct Place {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("lens-kept-\(UUID().uuidString)")
    let text: KeptText
    let world = World(), hearer = Hearer(), live = LiveTurn()

    init() throws { text = try KeptText(folder: folder) }

    /// Lens started afresh, on what is on the disk.
    func sound(_ missing: SpeechFailure? = nil, text: KeptText? = nil) -> KeptSound {
        let (world, hearer) = (world, hearer)
        return KeptSound(.init(recogniser: { _ in if let missing { throw missing }; return hearer }, settings: { .init() }, live: live,
                               charging: { world.charging }, locked: { world.locked }, listening: { world.listening }, now: { world.now },
                               afterLive: .milliseconds(30), told: { world.told($0) }), text: text ?? self.text)
    }

    func run(_ sound: KeptSound, _ sources: [Glasses]) async {
        await sound.work(sources) {
            var all = KeptAmount()
            for source in sources { all.seconds += try await source.amount.seconds }
            return all
        }
    }

    var lines: [KeptText.Line] { get throws { try text.lines(from: .distantPast, to: .distantFuture) } }
    var said: [String] { get throws { try lines.map(\.text) } }
    func gone() { try? FileManager.default.removeItem(at: folder) }
}

/// A stretch whose first sample says which it is, `at` seconds after noon.
private func stretch(_ which: Int, at: Double, seconds: Int = 10, start: String = "0000000a") -> KeptStretch {
    KeptStretch(start: start, blocks: UInt32(which * 100)...UInt32(which * 100 + 41), samples: [Int16](repeating: Int16(which), count: seconds * 16_000), began: noon + at)
}

@MainActor private func until(_ what: String, _ so: () -> Bool) async throws {
    for _ in 0..<400 {
        if so() { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    throw Wrong(what: "waited in vain: \(what)")
}

@MainActor func keptTests() async {
    await test("kept sound: the oldest first, from the glasses and the phone alike, among the live lines with the times it was said") {
        let place = try Place()
        defer { place.gone() }
        try place.text.add(.init(at: noon + 150, text: "Live."))
        let glasses = Glasses([stretch(1, at: 0), stretch(3, at: 200)], place.text), phone = Glasses([stretch(2, at: 100, start: "00000009")], place.text)
        await place.run(place.sound(), [glasses, phone])
        try same(place.hearer.heard, [1, 2, 3], "the order")
        try same(try place.said, ["said 1.", "And more", "said 2.", "And more", "Live.", "said 3.", "And more"])
        try same(try place.lines.map { $0.at.timeIntervalSince(noon) }, [1, 5, 101, 105, 150, 201, 205])
        let left = await glasses.held.count + phone.held.count
        try same(left, 0, "the sound was not let go")
        try same(try place.lines.map(\.late), [true, true, true, true, false, true, true])
    }

    await test("kept sound: nothing is forgotten on the glasses before its text is saved, and nothing is done twice after a cut") {
        let place = try Place()
        defer { place.gone() }
        let glasses = Glasses([stretch(1, at: 0), stretch(2, at: 100), stretch(3, at: 200)], place.text)
        // Lens is ended while the second is being turned into text.
        place.hearer.hangs = [2]
        let first = place.sound()
        let job = Task { await place.run(first, [glasses]) }
        try await until("the second") { place.hearer.heard == [1, 2] }
        try same(await glasses.held.count, 2, "let go too early")
        job.cancel()
        await job.value
        try same(try place.said, ["said 1.", "And more"])
        // The next start, on the same files. This time the link goes just before the glasses are told.
        let again = try KeptText(folder: place.folder)
        let second = stretch(2, at: 100)
        try again.save(second, KeptSound.lines([HeardWord(text: "said 2.", start: 1, end: 2)], second, now: place.world.now), finished: place.world.now, battery: true)
        try same(await glasses.held.count, 2)
        await place.run(place.sound(text: again), [glasses])
        try same(place.hearer.heard, [1, 2, 3], "one was done twice, or left out")
        try same(try again.lines(from: .distantPast, to: .distantFuture).map(\.text), ["said 1.", "And more", "said 2.", "said 3.", "And more"])
        try expect(await glasses.held.isEmpty, "still held")
    }

    await test("kept sound: a lost link leaves all of it, and it goes on with the next connection") {
        let place = try Place()
        defer { place.gone() }
        let glasses = Glasses([stretch(1, at: 0)], place.text), sound = place.sound()
        await glasses.lose(true)
        await place.run(sound, [glasses])
        try same(await sound.state.held, .link)
        try same(try place.said, [])
        await glasses.lose(false)
        await place.run(sound, [glasses])
        try same(try place.said, ["said 1.", "And more"])
        try same(await sound.state.held, nil)
    }

    await test("kept sound: blocks heard as they came, and deleted text, do not come back") {
        let place = try Place()
        defer { place.gone() }
        try place.text.heardLive("0000000a", [100...141])
        await place.run(place.sound(), [Glasses([stretch(1, at: 0), stretch(2, at: 100)], place.text)])
        try same(place.hearer.heard, [2])
        try place.text.deleteAll()
        try same(try place.said, [])
        await place.run(place.sound(), [Glasses([stretch(2, at: 100)], place.text)])
        try same(place.hearer.heard, [2], "done again")
    }

    await test("kept sound: a live sentence takes the recogniser at once, and the old one is done after it, whole and once") {
        let place = try Place()
        defer { place.gone() }
        let glasses = Glasses([stretch(1, at: 0)], place.text)
        place.hearer.hangs = [1]
        let sound = place.sound()
        let job = Task { await place.run(sound, [glasses]) }
        try await until("the old one") { place.hearer.heard == [1] }
        place.live.begin()
        // Broken off before `begin` has done its work, so live sound waits for nothing.
        try await until("broken off") { place.hearer.cancelled >= 1 }
        try await Task.sleep(for: .milliseconds(150))
        try same(place.hearer.heard, [1], "begun again while live sound was at it")
        try same(await glasses.held.count, 1)
        place.live.end()
        await job.value
        try same(place.hearer.heard, [1, 1])
        try same(try place.said, ["said 1.", "And more"])
        try same(await glasses.fetched, 1, "it was fetched again")
    }

    await test("kept sound: live sentences of the brain itself count as live") {
        let live = LiveTurn(), hearer = Hearer()
        hearer.hangs = [7]
        let mind = PhoneMind(.init(recogniser: { _ in hearer }, ai: { PhoneFirst(account: nil) }, translation: PhoneTranslation(), settings: { .init() }, day: { .init() }, live: live))
        try expect(!live.busy, "busy before")
        let job = Task { try await mind.transcribe(HeardSentence(number: 1, samples: [Int16](repeating: 7, count: 16_000), began: noon)) }
        try await until("busy") { live.busy }
        job.cancel()
        _ = try? await job.value
        try expect(!live.busy, "still busy after")
    }

    await test("kept sound: up to 15 minutes at once; of more, 10 minutes an hour on the battery and all of it on the charger") {
        let short = try Place()
        defer { short.gone() }
        await short.run(short.sound(), [Glasses((0..<15).map { stretch($0, at: Double($0) * 60, seconds: 60) }, short.text)])
        try same(short.hearer.heard.count, 15, "a short one")

        let place = try Place()
        defer { place.gone() }
        let glasses = Glasses((0..<40).map { stretch($0, at: Double($0) * 60, seconds: 60) }, place.text)
        var sound = place.sound()
        await place.run(sound, [glasses])
        try same(place.hearer.heard.count, 10, "the first hour")
        try same(await sound.state.held, .charger)
        // Neither time nor a new start of Lens gives more than that.
        place.world.pass(1800)
        sound = place.sound()
        await place.run(sound, [glasses])
        try same(place.hearer.heard.count, 10, "half an hour later")
        try same(await sound.state.line, "About 30 min of kept sound waits. 10 min turned into text today.")
        place.world.pass(1900)
        await place.run(sound, [glasses])
        try same(place.hearer.heard.count, 20, "the second hour")
        place.world.pass(3700)
        await place.run(sound, [glasses])
        try same(place.hearer.heard.count, 30, "what is left of a long one is no short one")
        place.world.charging = true
        await place.run(sound, [glasses])
        try same(place.hearer.heard, Array(0..<40), "on the charger")
        try same(await sound.state.held, nil)
        try expect(!place.text.long, "still a long one")
    }

    await test("kept sound: a phone that cannot turn speech into text leaves it on the glasses, fetches nothing and says so") {
        let place = try Place()
        defer { place.gone() }
        let glasses = Glasses([stretch(1, at: 0, seconds: 120)], place.text)
        let sound = place.sound(.needsDownload("en-US"))
        await place.run(sound, [glasses])
        try same(await glasses.held.count, 1)
        try same(await glasses.fetched, 0)
        try same(await sound.state.line, "About 2 min of kept sound waits.")
        let words = await sound.state.problem ?? ""
        try expect(words.hasPrefix("Kept sound cannot be turned into text now, so it stays where it is. ") && words.hasSuffix("has to be downloaded from Apple first."), words)
        await place.run(place.sound(), [glasses])
        try same(place.hearer.heard, [1])
    }

    await test("kept sound: a failure, or silence from a locked phone, loses nothing; it is tried again later, and at once when unlocked") {
        let place = try Place()
        defer { place.gone() }
        let glasses = Glasses([stretch(1, at: 0)], place.text), sound = place.sound()
        place.hearer.fails = true
        await place.run(sound, [glasses])
        try same(await sound.state.held, .cannot("Speech recognition stopped (test 1)."))
        await place.run(sound, [glasses])
        try same(await glasses.fetched, 1, "fetched again at once")
        place.world.pass(61)
        place.hearer.fails = false
        place.hearer.deaf = true
        place.world.locked = true
        await place.run(sound, [glasses])
        try same(await sound.state.held, .cannot("Unlock this iPhone for it."))
        try same(await glasses.held.count, 1, "silence was believed")
        place.world.locked = false
        place.hearer.deaf = false
        await place.run(sound, [glasses])
        try same(try place.said, ["said 1.", "And more"])
        // Unlocked and heard twice, there is no word in it.
        let still = Glasses([stretch(2, at: 100)], place.text)
        place.hearer.deaf = true
        await place.run(sound, [still])
        try expect(await still.held.isEmpty, "noise is held for ever")
        try same(try place.said.count, 2)
    }

    await test("kept sound: with listening off it waits, and nearly full glasses are said to be") {
        let place = try Place()
        defer { place.gone() }
        place.world.listening = false
        let glasses = Glasses([stretch(1, at: 0)], place.text), sound = place.sound()
        await place.run(sound, [glasses])
        try same(await sound.state.held, .listeningOff)
        try same(place.hearer.heard, [])
        try same(KeptState(amount: .init(seconds: 5400, full: 0.85), held: nil).problem, "The glasses' storage is 85 % full. When it is full, the oldest sound is lost.")
        try same(KeptState(amount: .init(seconds: 5400, full: 0.5), held: nil).problem, nil)
        try same(KeptState(amount: .init(seconds: 5400)).line, "About 1 h 30 min of kept sound waits.")
        try same(KeptState().line, "No kept sound waits.")
    }

    await test("kept sound: a time nobody knows is said to be a guess, and what comes first is what has none") {
        let place = try Place()
        defer { place.gone() }
        var lost = stretch(5, at: 0)
        lost.began = nil
        await place.run(place.sound(), [Glasses([stretch(1, at: 0)], place.text), Glasses([lost], place.text)])
        try same(place.hearer.heard, [5, 1])
        try same(try place.lines.filter { !$0.sure }.map(\.text), ["said 5.", "And more"])
    }
}
