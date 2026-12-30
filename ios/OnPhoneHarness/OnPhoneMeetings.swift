import Foundation

/// Meetings with no relay: sound cut and kept on disk, made text whatever breaks off, and written up by a provider that is played or by a
/// small model that is. The meeting is made up.

private let ten = Date(timeIntervalSince1970: 1_800_000_000)

/// Says the line its sound's first sample stands for.
private final class Reader: Recogniser, @unchecked Sendable {
    static let said: [Int16: String] = [
        1: "The old pump is leaking again.", 2: "Then we buy the new one for 1,240 euros.", 3: "I'll book the crane by Thursday.", 4: "Somebody has to pay the invoice.",
    ]
    let longest = 300.0
    private let lock = NSLock()
    private var counts: [Int16: Int] = [:]
    private var broken: Set<Int16> = [], silent = false
    func times(_ which: Int16) -> Int { lock.withLock { counts[which] ?? 0 } }
    func breaks(_ which: Set<Int16>) { lock.withLock { broken = which } }
    func deaf(_ is: Bool) { lock.withLock { silent = `is` } }

    func session(language: String, vocabulary: [String]) async throws -> any RecogniserSession { Session(self) }

    private final class Session: RecogniserSession, @unchecked Sendable {
        let results: AsyncThrowingStream<Recognised, any Error>
        private let out: AsyncThrowingStream<Recognised, any Error>.Continuation
        private let owner: Reader
        private var fails = false
        init(_ owner: Reader) {
            self.owner = owner
            (results, out) = AsyncThrowingStream<Recognised, any Error>.makeStream()
        }
        func feed(_ pcm: [Int16]) {
            let which = pcm.first ?? 0
            let silent = owner.lock.withLock {
                owner.counts[which, default: 0] += 1
                fails = owner.broken.contains(which)
                return owner.silent
            }
            if !fails, !silent, let text = Reader.said[which] { out.yield(.settled([HeardWord(text: text, start: 0, end: Double(pcm.count) / 16_000)])) }
        }
        func end() { fails ? out.finish(throwing: SpeechFailure.recogniser("test 1")) : out.finish() }
        func cancel() { out.finish() }
    }
}

private final class Desk: @unchecked Sendable {
    private let lock = NSLock()
    private var values = (now: ten + 7200, locked: false, more: false)
    private var ids: [String] = []
    var now: Date { lock.withLock { values.now } }
    var locked: Bool { get { lock.withLock { values.locked } } set { lock.withLock { values.locked = newValue } } }
    var more: Bool { get { lock.withLock { values.more } } set { lock.withLock { values.more = newValue } } }
    func pass(_ seconds: Double) { lock.withLock { values.now += seconds } }
    func written(_ id: String) { lock.withLock { ids.append(id) } }
    var done: [String] { lock.withLock { ids } }
}

/// A small model on the phone: gives what it is told to, and notes what it was asked.
private final class Small: OnPhoneModel, @unchecked Sendable {
    let missing: OnPhoneModelMissing? = nil
    let can: Set<AIAbility> = [.schema]
    let context: Int
    private let lock = NSLock()
    private var all: [AIRequest] = []
    private let says: @Sendable (AIRequest) -> JSONValue
    var asked: [AIRequest] { lock.withLock { all } }
    init(context: Int = 4096, _ says: @escaping @Sendable (AIRequest) -> JSONValue) { (self.context, self.says) = (context, says) }
    /// Only what changes counts here.
    func size(of request: AIRequest) async -> Int { request.user.count / 3 }
    func ask(_ request: AIRequest) async throws -> AIReply {
        lock.withLock { all.append(request) }
        let made = says(request)
        return AIReply(text: made.text, data: made)
    }
    func stream(_ request: AIRequest) -> AsyncThrowingStream<AIPiece, any Error> { .init { $0.finish() } }
}

private func line(_ text: String, _ from: Int...) -> JSONValue { ["text": .string(text), "lines": .array(from.map(JSONValue.int))] }
private func job(_ who: String, _ task: String, _ due: String, _ when: String, _ from: Int...) -> JSONValue {
    ["who": .string(who), "task": .string(task), "due": .string(due), "when": .string(when), "lines": .array(from.map(JSONValue.int))]
}
private func reply(title: String = "", point: [JSONValue] = [], summary: [JSONValue] = [], decisions: [JSONValue] = [], tasks: [JSONValue] = []) -> JSONValue {
    ["title": .string(title), "point": .array(point), "summary": .array(summary), "decisions": .array(decisions), "tasks": .array(tasks), "questions": []]
}
private let pump = reply(title: "Pump and crane", point: [line("The new pump is bought for 1,240 euros.", 2)], summary: [line("The old pump leaks.", 1), line("The mayor resigned.")],
                         tasks: [job("you", "Book the crane", "by Thursday", "2027-01-21T09:00", 3), job("Marcus", "Pay the invoice", "", "", 4)])

private struct Bench {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("lens-meetings-\(UUID().uuidString)")
    let reader = Reader(), desk = Desk()
    var rules: BrainRules { .shared }

    func store() throws -> KeptMeetings { try KeptMeetings(folder: folder) }

    func keeper(_ store: KeptMeetings, _ writer: MeetingWriter?, apple: MeetingWriter? = nil) -> MeetingKeeper {
        let (reader, desk) = (reader, desk)
        return MeetingKeeper(.init(recogniser: { _ in reader }, settings: { .init() }, live: LiveTurn(), locked: { desk.locked }, writer: { writer }, apple: { apple }, more: { desk.more },
                                   now: { desk.now }, written: { desk.written($0) }), store: store)
    }

    /// Four sentences of nine seconds, the third marked as the wearer's.
    func record(_ store: KeptMeetings, _ which: ClosedRange<Int16> = 1...4) throws {
        if store["m"] == nil { try store.begin(KeptMeeting(id: "m", started: ten)) }
        let tape = MeetingTape(store, "m")
        for one in which { _ = try say(tape, one, ten + Double(one) * 60) }
        try tape.end()
    }

    /// 40 ms at a time, and then nobody speaks. Whether the stretch ended there.
    func say(_ tape: MeetingTape, _ which: Int16, _ at: Date, seconds: Double = 9) throws -> Bool {
        let mark: UInt8 = which == 3 ? 1 : 0
        for step in 0..<Int(seconds * 25) {
            _ = try tape.sound([Int16](repeating: which, count: 640), own: [mark | 4, mark | 4], now: at + Double(step + 1) * 0.04)
        }
        return try tape.quiet(32_000)
    }

    func over(_ store: KeptMeetings, _ id: String = "m") throws { _ = try store.change(id) { $0.ended = ten + 600 } }
    var sounds: Int { ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).count { $0.hasSuffix(".sound") } }
}

private func account(_ meter: UsageMeter) -> MeetingWriter { .account(client(meter: meter), ownServer: false, terms: []) }

@MainActor func meetingTests() async {
    await test("a meeting becomes text and a write-up, and its sound is gone as soon as its text is saved") {
        let bench = Bench(), store = try bench.store(), meter = freshMeter()
        Stub.lay(.json(Say.claude(pump.text)))
        try bench.record(store)
        try same(bench.sounds, 4)
        try same(store.waiting("m"), [0, 1, 2, 3])
        let keeper = bench.keeper(store, account(meter))
        await keeper.work()
        // Nothing is sent before the meeting is over.
        try same([Stub.asked.count, bench.sounds, store["m"]?.lines.count ?? 0], [0, 0, 4])
        try same(store["m"]?.lines.map(\.mine), [false, false, true, false])
        try same(store["m"]?.lines[1].at, ten + 120)
        try bench.over(store)
        await keeper.work()
        let made = try store["m"].unwrapped()
        try same([made.title, made.by?.rawValue ?? "", made.problem ?? ""], ["Pump and crane", "account", ""])
        let at = { (n: Int) in PhoneMind.stamp(ten + Double(n) * 60) }
        try same(made.writeUp?.point, [.init(text: "The new pump is bought for 1,240 euros.", spans: [[at(2), at(2)]])])
        // What named no line is gone, and nobody there is called Marcus.
        try same(made.writeUp?.summary.map(\.text), ["The old pump leaks."])
        try same(made.writeUp?.tasks.map(\.who), ["you", "someone"])
        try same(made.writeUp?.tasks[0].date.map { Calendar.current.component(.hour, from: $0) }, 9)
        try expect(made.summary.hasPrefix("Pump and crane\n\n## Main point\nThe new pump"), made.summary)
        try same(bench.desk.done, ["m"])
        try expect((meter.today.by["meetings"] ?? 0) > 0, "not counted")
        let sent = Stub.asked[0].body["messages"]?[0]?["content"]?.string ?? ""
        try expect(sent.contains("[3] You (the wearer): I'll book the crane"), sent)
        // Done is done.
        await keeper.work()
        try same(Stub.asked.count, 1)
        // As Lens finds it when it starts again.
        try same(try bench.store().list, store.list)
    }

    await test("Lens closed in the middle: what was written down is there, nothing twice, and the meeting goes on") {
        let bench = Bench(), store = try bench.store()
        try store.begin(KeptMeeting(id: "m", started: ten))
        let tape = MeetingTape(store, "m")
        for step in 0..<130 { _ = try tape.sound([Int16](repeating: 1, count: 640), own: nil, now: ten + Double(step) * 0.04) }
        // Being recorded, it is not read.
        try same([bench.sounds, store.waiting("m").count], [1, 0])
        let again = try bench.store()
        try same(again.waiting("m"), [0])
        let left = try again.sound("m", 0).unwrapped()
        try expect(left.seconds >= 3.9 && left.samples.first == 1 && left.own.first == 2, "\(left.seconds) s left of 5.2")
        try same(again["m"]?.ended, nil)
        await bench.keeper(again, nil).work()
        try bench.record(again, 2...2)
        // Closed between saving the text and deleting the sound: made as if it were still there.
        try again.record("m", 0, began: ten, [Int16](repeating: 1, count: 320), own: [2])
        let third = try bench.store()
        try same(third.waiting("m"), [1])
        await bench.keeper(third, nil).work()
        try same(third["m"]?.lines.map(\.text), [Reader.said[1]!, Reader.said[2]!])
        try same([bench.reader.times(1), bench.reader.times(2), bench.sounds], [1, 1, 0])
    }

    await test("sound is cut where nobody speaks, after twenty seconds at the latest, and when nothing more comes") {
        let bench = Bench(), store = try bench.store()
        try store.begin(KeptMeeting(id: "m", started: ten))
        let tape = MeetingTape(store, "m")
        try expect(try bench.say(tape, 1, ten), "not cut at a long quiet")
        var cuts = 0
        for step in 0..<1000 { if try tape.sound([Int16](repeating: 2, count: 640), own: nil, now: ten + 60 + Double(step) * 0.04) { cuts += 1 } }
        try same(cuts, 2)
        _ = try tape.sound([3, 3, 3], own: nil, now: ten + 200)
        try same(try tape.tick(ten + 201), false)
        try same(try tape.tick(ten + 204), true)
        try same(try tape.tick(ten + 300), false)
        try same(store.waiting("m").compactMap { store.sound("m", $0)?.seconds }.map { ($0 * 100).rounded() / 100 }, [9, 20, 20, 0.02])
    }

    await test("a locked iPhone that hears nothing is not believed, and one stretch that cannot be read does not hold up the rest") {
        let bench = Bench(), store = try bench.store()
        try bench.record(store, 1...2)
        bench.reader.deaf(true)
        bench.desk.locked = true
        let keeper = bench.keeper(store, nil)
        await keeper.work()
        try same([store.waiting("m").count, store["m"]?.lines.count ?? 0], [2, 0])
        bench.reader.deaf(false)
        bench.desk.locked = false
        bench.reader.breaks([1])
        await keeper.work()
        try same(store["m"]?.lines.map(\.text), [Reader.said[2]!])
        try same(store.waiting("m"), [0])
        for _ in 0..<6 {
            bench.desk.pass(3600)
            await keeper.work()
        }
        // Given up after a while, and said so.
        try same(store.waiting("m"), [])
        try expect((store["m"]?.missed ?? 0) > 8, "\(store["m"]?.missed ?? 0)")
    }

    await test("a write-up that fails waits and says why; one that costs is not asked for again and again") {
        let bench = Bench(), store = try bench.store()
        try bench.record(store)
        try bench.over(store)
        Stub.play { _ in .json(Say.claude("I would rather not.")) }
        let keeper = bench.keeper(store, account(freshMeter()))
        for _ in 0..<8 {
            await keeper.work()
            bench.desk.pass(1000)
        }
        try same(Stub.asked.count, MeetingKeeper.mostAsks)
        try same(store["m"]?.problem, "The answer could not be read as a write-up.")
        try same([store["m"]?.lines.count ?? 0, bench.desk.done.count], [4, 0])
        // Asked for by hand, it goes.
        Stub.lay(.json(Say.claude(pump.text)))
        await keeper.writeNow("m", apple: false)
        try same([store["m"]?.title ?? "", store["m"]?.problem ?? ""], ["Pump and crane", ""])

        // The day's limit costs nothing: it is tried for as long as it takes.
        let other = Bench(), kept = try other.store(), meter = freshMeter()
        meter.cap = .init(dollars: 0.0001)
        try other.record(kept)
        try other.over(kept)
        Stub.lay(.json(Say.claude(pump.text)))
        let waits = other.keeper(kept, account(meter))
        for _ in 0..<5 {
            await waits.work()
            other.desk.pass(1000)
        }
        try same(Stub.asked.count, 0)
        try expect(kept["m"]?.problem?.contains("limit for AI is reached") == true, kept["m"]?.problem ?? "nothing said")
        await waits.work()
        meter.cap = .init()
        await waits.work()
        try same(Stub.asked.count, 0)
        // Lens comes to the front: no waiting for the next turn.
        await waits.freshStart()
        await waits.work()
        try same(kept["m"]?.by, .account)
    }

    await test("nobody to write it up: the words stay, and it says so; an empty meeting asks nobody") {
        let bench = Bench(), store = try bench.store()
        try bench.record(store)
        try bench.over(store)
        try store.begin(KeptMeeting(id: "e", started: ten, ended: ten + 60))
        await bench.keeper(store, nil).work()
        try same(store["m"]?.problem, MeetingKeeper.nobody)
        try same(store["m"]?.written, nil)
        try same([store["e"]?.written == nil, store["e"]?.writeUp == nil], [false, true])
    }

    await test("lines that come late from the glasses are taken once, in their place, and it is written up afresh once") {
        let bench = Bench(), store = try bench.store()
        try bench.record(store, 1...2)
        try bench.over(store)
        Stub.play { _ in .json(Say.claude(pump.text)) }
        let keeper = bench.keeper(store, account(freshMeter()))
        await keeper.work()
        try same(Stub.asked.count, 1)
        let late = [KeptMeeting.Line(at: ten + 90, text: "The crane costs extra.", late: true)]
        for _ in 0..<2 { try store.late("m", late, now: bench.desk.now) }
        try same(store["m"]?.lines.map(\.text), [Reader.said[1]!, "The crane costs extra.", Reader.said[2]!])
        await keeper.work()
        try same(Stub.asked.count, 1)
        bench.desk.pass(200)
        bench.desk.more = true
        await keeper.work()
        try same(Stub.asked.count, 1)
        bench.desk.more = false
        await keeper.work()
        await keeper.work()
        try same(Stub.asked.count, 2)
        try same(store["m"]?.stale, nil)
    }

    await test("a late line since taken for television leaves the meeting, which is written up afresh without it") {
        let bench = Bench(), store = try bench.store()
        try bench.record(store, 1...2)
        try bench.over(store)
        let one = KeptMeeting.Line(at: ten + 90, text: "Tonight at nine, a new series.", late: true), other = KeptMeeting.Line(at: ten + 95, text: "The crane costs extra.", late: true)
        try store.late("m", [one, other], now: bench.desk.now)
        Stub.play { _ in .json(Say.claude(pump.text)) }
        let keeper = bench.keeper(store, account(freshMeter()))
        await keeper.work()
        try store.late("m", [other], media: [one], now: bench.desk.now)
        try same(store["m"]?.lines.map(\.text), [Reader.said[1]!, other.text, Reader.said[2]!])
        try expect(store["m"]?.stale != nil, "it is not written up afresh")
        let before = store["m"]
        try store.late("m", [other], media: [one], now: bench.desk.now + 60)
        try same(store["m"], before)
        bench.desk.pass(200)
        await keeper.work()
        try same(Stub.asked.count, 2)
        try expect(Stub.asked[1].body.text.contains("crane costs") && !Stub.asked[1].body.text.contains("series"), "television went to the provider")
    }

    await test("a meeting has the moments marked in it, in its own words, and tells the card before the next one what was decided and taken on") {
        let bench = Bench(), store = try bench.store()
        try bench.record(store)
        try bench.over(store)
        Stub.play { _ in .json(Say.claude(pump.text)) }
        await bench.keeper(store, account(freshMeter())).work()
        let marks = MarkedMoments(folder: bench.folder.appendingPathComponent("marked"))
        try marks.add(.init(id: "in", at: ten + 125, note: "Price"))
        try marks.add(.init(id: "after", at: ten + 700))
        guard let meeting = store["m"] else { throw Wrong(what: "no meeting") }
        let found = try marks.during(meeting)
        try same(found.map(\.id), ["in"])
        try same(found[0].words, Reader.said[1]! + " " + Reader.said[2]!)
        try expect(meeting.shared(found).hasSuffix("\n\n## Marked\n- \(found[0].line)"), meeting.shared(found))
        try same(meeting.shared([]), meeting.summary)
        try same(meeting.past?.title, "Pump and crane")
        try same(meeting.past?.lines, ["You: Book the crane (by Thursday)", "Someone: Pay the invoice"])
        try same(KeptMeeting(id: "n", started: ten).past, nil)
    }

    await test("a long meeting on the phone's model: in parts that fit, put together, and broken off it goes on where it was") {
        let bench = Bench(), store = try bench.store()
        let lines = (0..<400).map { KeptMeeting.Line(at: ten + Double($0) * 10, text: "The pump number \($0) is leaking and somebody must repair it.") }
        try store.begin(KeptMeeting(id: "m", started: ten, ended: ten + 4000, lines: lines))
        let model = Small { asked in
            if asked.system.hasPrefix("A long meeting") { return ["title": "Leaking pumps", "point": [line("The pumps are leaking.", 1)], "summary": []] }
            return reply(title: "Pumps", point: [line("The pump is leaking.", 1)], tasks: [job("you", "Repair the pump", "", "", 2), job("someone", "Walk the dog", "", "", 2)])
        }
        let writer = MeetingWriter.apple(model, terms: [])
        await bench.keeper(store, writer).work()
        let made = try store["m"].unwrapped()
        try same([made.title, made.by?.rawValue ?? ""], ["Leaking pumps", "phone"])
        let asked = model.asked
        try expect(asked.count >= 5 && asked.allSatisfy { $0.user.count / 3 + MeetingWriter.room <= 4096 }, "\(asked.count) requests")
        try expect(asked[1].user.hasPrefix("This is part 2 of "), String(asked[1].user.prefix(60)))
        // No line was the wearer's, and nobody spoke of a dog. The same task from every part is one.
        try same(made.writeUp?.tasks.map { "\($0.who): \($0.task)" }, ["someone: Repair the pump"])
        try same([made.parts == nil, made.partsOf == nil], [true, true])

        // Broken off after three parts.
        let count = asked.count
        _ = try store.change("m") { ($0.written, $0.writeUp) = (nil, nil) }
        let parts = OSAllocated()
        _ = try? await writer.write(made) { done, of in
            if done.count <= 3 { _ = try? store.change("m") { ($0.parts, $0.partsOf) = (done, of) } }
            parts.add()
        }
        let before = model.asked.count
        try same(before, count * 2)
        await bench.keeper(store, writer).work()
        try same(model.asked.count - before, count - 3)
        try same(store["m"]?.title, "Leaking pumps")
    }

    await test("a meeting deleted is gone with its sound, also while it is worked on, and it is in no backup") {
        let bench = Bench(), store = try bench.store()
        try bench.record(store)
        try expect(try bench.folder.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true, "it would be in a backup")
        try store.delete("m")
        try same([store.list.count, bench.sounds], [0, 0])
        try store.heard("m", 0, [.init(at: ten, text: "late")])
        try store.late("m", [.init(at: ten, text: "late")], now: ten)
        try same(try FileManager.default.contentsOfDirectory(atPath: bench.folder.path), [])
    }

    await test("where a line is from: every line of the transcript in the stretch, and no other") {
        let at = { (n: Int) in PhoneMind.stamp(ten + Double(n)) }
        let spans = [[at(10), at(20)], [at(40), at(40)]]
        try same([9, 10, 15, 20, 21, 40, 41].map { WriteUp.covers(spans, at($0)) }, [false, true, true, true, false, true, false])
        try same([WriteUp.covers([], at(1)), WriteUp.covers(spans, "nonsense")], [false, false])
    }

    // Only where the Mac has Apple Intelligence, and only by hand: what it writes is for people to judge.
    if ProcessInfo.processInfo.environment["MEETING_TRIAL"] != nil { await meetingTrial() }
}

private final class OSAllocated: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func add() { lock.withLock { count += 1 } }
}

private extension Optional {
    func unwrapped() throws -> Wrapped {
        guard let self else { throw Wrong(what: "nothing there") }
        return self
    }
}

/// Apple's model, with what it wrote before anything is left out.
private struct Loud: OnPhoneModel {
    let model = AppleModel()
    var missing: OnPhoneModelMissing? { model.missing }
    var can: Set<AIAbility> { model.can }
    var context: Int { model.context }
    func size(of request: AIRequest) async -> Int { await model.size(of: request) }
    func ask(_ request: AIRequest) async throws -> AIReply {
        let made = try await model.ask(request)
        log("trial: \(await model.size(of: request)) tokens in; wrote \(made.data?.text ?? made.text)")
        return made
    }
    func stream(_ request: AIRequest) -> AsyncThrowingStream<AIPiece, any Error> { model.stream(request) }
}

@MainActor private func meetingTrial() async {
    let model = Loud()
    guard model.missing == nil else { return log("trial: \(model.missing!.message)") }
    log("trial: context \(model.context), languages \(model.model.languages.count)")
    let rules = BrainRules.shared
    for (what, system, form) in [("rules", rules.text("meetingRules"), JSONValue?.none), ("rules and form", rules.text("meetingRules"), rules("MEETING_FORM")), ("merging", rules.text("mergeRules"), rules("MEETING_TOP"))] {
        log("trial: \(what) \(await model.size(of: AIRequest(purpose: .meetings, tier: .smart, system: system, user: "", maxTokens: 1, schema: form))) tokens")
    }
    for name in ["trial-short.txt", "trial-long.txt"] {
        let text = (try? String(contentsOfFile: "trial/\(name)", encoding: .utf8)) ?? (try? String(contentsOfFile: name, encoding: .utf8)) ?? ""
        let lines = text.split(separator: "\n").enumerated().map { KeptMeeting.Line(at: ten + Double($0.offset) * 8, text: String($0.element.drop { $0 == "*" }), mine: $0.element.hasPrefix("*")) }
        guard !lines.isEmpty else { continue }
        let began = Date()
        do {
            let made = try await MeetingWriter.apple(model, terms: []).write(KeptMeeting(id: "t", started: ten, ended: ten + 60, lines: lines)) { done, _ in log("trial: part \(done.count) after \(Int(Date().timeIntervalSince(began))) s") }
            log("\n=== \(name): \(lines.count) lines, \(text.count) letters, \(Int(Date().timeIntervalSince(began))) s\n\(BrainRules.shared.text("meetingText", made.json))\n")
        } catch { log("trial: \(name) failed: \(error.localizedDescription)") }
    }
}
