import Foundation

/// Turns the sound of the meetings on this phone into text, and writes up those that are over. All that waits is on the disk
/// (`KeptMeetings`), so it goes on wherever it was broken off.
actor MeetingKeeper {
    struct Parts: Sendable {
        var recogniser: @Sendable (String) async throws -> any Recogniser
        var settings: @Sendable () -> PhoneMind.Settings
        /// A question to the glasses goes before this, and this before sound the glasses kept.
        var live: LiveTurn
        /// The iPhone is locked: that nothing was heard is not believed then.
        var locked: @Sendable () async -> Bool = { false }
        /// Who writes up, or nil when nobody can.
        var writer: @Sendable () -> MeetingWriter?
        /// Apple's model, for when the wearer asks for it by name.
        var apple: @Sendable () -> MeetingWriter? = { nil }
        /// Sound the glasses kept may still belong in a meeting that is written up already.
        var more: @Sendable () async -> Bool = { false }
        var now: @Sendable () -> Date = { Date() }
        /// Something changed, for the pages.
        var told: @Sendable () async -> Void = {}
        /// Lines that were just heard in this meeting.
        var heard: @Sendable (String, [String]) async -> Void = { _, _ in }
        /// This one was just written up.
        var written: @Sendable (String) async -> Void = { _ in }
    }

    static let nobody = "Nothing on this iPhone can write it up: there is no AI key, and Apple Intelligence is not there. Add a key in Settings, This phone."
    static let unlock = "Unlock this iPhone, so that the rest can be turned into text."
    /// How often a stretch is tried before it is given up, while others work.
    static let mostTries = 5
    /// How often a write-up is asked for by itself. After that the wearer has to.
    static let mostAsks = 3
    /// Between two tries at a write-up, and how long it waits for more late lines.
    static let between = 900.0, settled = 120.0
    /// Waits this long for a question to be over.
    static let patience = Duration.seconds(5)

    private let parts: Parts
    private let store: KeptMeetings
    private var working = false
    private var again = false
    /// What is being written up now.
    private(set) var writing: String?
    private var failed: [String: (times: Int, until: Date, locked: Bool)] = [:]
    /// Why speech cannot be turned into text now.
    private(set) var held: String?
    private var nextAsk: [String: Date] = [:]

    init(_ parts: Parts, store: KeptMeetings) { (self.parts, self.store) = (parts, store) }

    /// Does all that can be done now. Called whenever there may be something, however often.
    func work() async {
        again = true
        guard !working else { return }
        working = true
        defer { working = false }
        while again, !Task.isCancelled {
            again = false
            await hear()
            for one in store.list where one.needsWriting { await write(one.id, by: parts.writer(), asked: false) }
        }
    }

    /// Lens is in front again, where the network and Apple's model are to be had: what failed for want of them need not wait.
    func freshStart() { nextAsk = [:] }

    /// The wearer asks for it, by either.
    func writeNow(_ id: String, apple: Bool) async {
        nextAsk[id] = nil
        _ = try? store.change(id) { ($0.tries, $0.problem) = (nil, nil) }
        await hear()
        await write(id, by: apple ? parts.apple() : parts.writer(), asked: true)
        await work()
    }

    // MARK: Sound into text

    private func hear() async {
        // What is recorded now first, so that its words come up on the page.
        for meeting in store.list.sorted(by: { ($0.ended == nil ? 0 : 1, $1.started) < ($1.ended == nil ? 0 : 1, $0.started) }) {
            for number in store.waiting(meeting.id) {
                guard !Task.isCancelled else { return }
                let name = "\(meeting.id) \(number)"
                if let before = failed[name], parts.now() < before.until {
                    guard before.locked, await !parts.locked() else { continue }
                }
                let settings = parts.settings()
                let recogniser: any Recogniser
                do {
                    recogniser = try await parts.recogniser(settings.language)
                    held = nil
                } catch {
                    held = error.localizedDescription
                    return await parts.told()
                }
                guard let sound = store.sound(meeting.id, number) else { continue }
                do {
                    let lines = try await words(sound, recogniser, settings)
                    try store.heard(meeting.id, number, lines)
                    failed[name] = nil
                    if !lines.isEmpty { await parts.heard(meeting.id, lines.map(\.text)) }
                } catch let error as KeptProblem where error == KeptMeetings.broken {
                    held = error.words
                    return await parts.told()
                } catch is CancellationError {
                    return
                } catch {
                    let locked = await parts.locked(), times = (failed[name]?.times ?? 0) + 1
                    OnPhoneLog.note("meeting: \(Int(sound.seconds)) s could not be turned into text")
                    if times >= Self.mostTries, !locked {
                        // The one thing that is let go: it cannot be read, and would hold the write-up up for ever.
                        try? store.heard(meeting.id, number, [], missed: sound.seconds)
                        failed[name] = nil
                    } else {
                        failed[name] = (locked ? times - 1 : times, parts.now() + min(KeptSound.tryAgain * pow(2, Double(times - 1)), KeptSound.tryAgainAtMost), locked)
                    }
                }
                await parts.told()
            }
        }
    }

    private func words(_ sound: MeetingSound, _ recogniser: any Recogniser, _ settings: PhoneMind.Settings) async throws -> [KeptMeeting.Line] {
        guard sound.seconds >= KeptSound.shortest else { return [] }
        let began = ContinuousClock.now
        while parts.live.busy, ContinuousClock.now - began < Self.patience { try await Task.sleep(for: .milliseconds(100)) }
        parts.live.begin()
        defer { parts.live.end() }
        // Nothing heard is looked at once more, as in `KeptSound`.
        for _ in 0..<2 {
            let heard = try await OnPhoneSpeech.hear(HeardSentence(number: 0, samples: sound.samples, began: sound.began), by: recogniser,
                                                     language: settings.language, vocabulary: [settings.phrase] + settings.terms, within: .seconds(60)).words
            let lines = KeptSound.split(heard)
            if !lines.isEmpty {
                return lines.map { line in
                    KeptMeeting.Line(at: sound.began + line.start, text: line.text, mine: BrainRules.shared("ownVerdict", sound.share(line.start, line.end)).string == "wearer")
                }
            }
        }
        if await parts.locked() { throw KeptProblem(Self.unlock) }
        return []
    }

    // MARK: The write-up

    private func write(_ id: String, by writer: MeetingWriter?, asked: Bool) async {
        guard let meeting = store[id], meeting.ended != nil, asked || meeting.needsWriting, writing == nil, store.waiting(id).isEmpty else { return }
        let now = parts.now()
        if !asked {
            if let until = nextAsk[id], now < until { return }
            if (meeting.tries ?? 0) >= Self.mostAsks { return }
            // What is written up is written afresh once all that was late is there.
            if let stale = meeting.stale {
                if now.timeIntervalSince(stale) < Self.settled { return }
                if await parts.more() { return }
            }
        }
        func over(_ problem: String?, tried: Bool = false) {
            _ = try? store.change(id) {
                $0.problem = problem
                if tried { $0.tries = ($0.tries ?? 0) + 1 }
            }
        }
        guard !meeting.lines.isEmpty else {
            _ = try? store.change(id) { ($0.written, $0.stale, $0.problem, $0.writeUp, $0.summary) = (now, nil, nil, nil, "") }
            return await parts.told()
        }
        guard let writer else {
            over(Self.nobody)
            return await parts.told()
        }
        writing = id
        await parts.told()
        do {
            let store = store
            var made = try await writer.write(meeting) { done, of in _ = try? store.change(id) { ($0.parts, $0.partsOf) = (done, of) } }
            let text = writer.rules.text("meetingText", made.json)
            // What is in Reminders stays so where the words are the same.
            for at in made.tasks.indices where store[id]?.writeUp?.tasks.contains(where: { $0.reminded == true && $0.task == made.tasks[at].task }) == true { made.tasks[at].reminded = true }
            let whole = made
            _ = try store.change(id) { one in
                one.writeUp = whole
                one.summary = text
                if let title = whole.title, !title.isEmpty { one.title = title }
                (one.by, one.written, one.problem, one.tries, one.parts, one.partsOf) = (writer.by, now, nil, nil, nil, nil)
                // Lines that came while it was being written are for the next time.
                if one.lines.count == meeting.lines.count { one.stale = nil } else { one.stale = one.stale ?? now }
            }
            writing = nil
            nextAsk[id] = nil
            await parts.written(id)
        } catch {
            writing = nil
            nextAsk[id] = now + Self.between
            if !(error is CancellationError) {
                // Nobody was reached, or nothing was sent: that costs nothing and may be tried for as long as it takes.
                let free: Set<AIError.Kind> = [.reach, .cap, .rate, .noKey, .credit, .server]
                over(error.localizedDescription, tried: !((error as? AIError).map { free.contains($0.kind) } ?? false))
                OnPhoneLog.note("meeting: not written up (\((error as? AIError)?.kind.rawValue ?? "other"))")
            }
        }
        await parts.told()
    }
}
