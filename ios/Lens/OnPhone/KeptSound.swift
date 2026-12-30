import Foundation

/// A stretch of sound the glasses kept while the phone was away: blocks that follow one another, as one piece of sound.
struct KeptStretch: Sendable, Equatable {
    /// Which start of the glasses it is from. Block numbers mean nothing across it.
    var start: String
    var blocks: ClosedRange<UInt32>
    /// 16 kHz, one channel.
    var samples: [Int16]
    /// When it was recorded, if anybody knows.
    var began: Date?
    var sure = true
    var seconds: Double { Double(samples.count) / Double(SilenceGate.rate) }
}

/// Where kept sound waits: the glasses' own storage, or blocks already on the phone.
protocol KeptSource: Sendable {
    /// The oldest stretch that is not done (`KeptText.isDone`), or nil when there is none.
    /// Asking takes nothing away: the same stretch comes again until it is done.
    func next() async throws -> KeptStretch?
    /// Its text is saved: the sound may go.
    func letGo(_ stretch: KeptStretch) async throws
}

/// How much sound waits, as near as can be told without fetching it.
struct KeptAmount: Sendable, Equatable {
    var seconds = 0.0
    /// How full the glasses' storage is, 0 to 1.
    var full = 0.0
}

/// How it stands, for Settings.
struct KeptState: Sendable, Equatable {
    enum Held: Sendable, Equatable {
        /// This phone cannot turn speech into text now, and why.
        case cannot(String)
        case charger
        case listeningOff
        /// The link was lost, or the glasses did not answer.
        case link
    }

    var amount = KeptAmount()
    /// Seconds done since midnight.
    var done = 0.0
    /// Why nothing is being done about what waits.
    var held: Held?

    /// How much waits and how much is done.
    var line: String {
        let done = done > 0 ? " \(Self.time(done)) turned into text today." : ""
        guard amount.seconds > 0 else { return "No kept sound waits." + done }
        return "About \(Self.time(amount.seconds)) of kept sound waits." + done
    }

    /// What the wearer should know: why it waits, and when the glasses are nearly full.
    var problem: String? {
        guard amount.seconds > 0 else { return nil }
        var words: [String] = []
        switch held {
        case .cannot(let why): words.append("Kept sound cannot be turned into text now, so it stays where it is. \(why)")
        case .charger: words.append("There is a lot of it, so it goes a part each hour, and all at once while this iPhone charges.")
        case .listeningOff: words.append("It waits until \u{201C}Listen all day\u{201D} is on again.")
        case .link: words.append("It goes on when the glasses are connected.")
        case nil: break
        }
        if amount.full >= KeptSound.nearlyFull { words.append("The glasses' storage is \(Int(amount.full * 100)) % full. When it is full, the oldest sound is lost.") }
        return words.isEmpty ? nil : words.joined(separator: " ")
    }

    static func time(_ seconds: Double) -> String {
        let minutes = Int((seconds / 60).rounded())
        if minutes < 1 { return "\(max(1, Int(seconds.rounded()))) s" }
        return minutes < 60 ? "\(minutes) min" : "\(minutes / 60) h \(minutes % 60) min"
    }
}

/// Says when live sound needs the recogniser, so that old sound gets out of its way at once.
final class LiveTurn: @unchecked Sendable {
    private let lock = NSLock()
    private var going = 0
    private var last: ContinuousClock.Instant?
    private var stop: (@Sendable () -> Void)?

    func begin() {
        let stop = lock.withLock {
            going += 1
            return self.stop
        }
        stop?()
    }

    func end() {
        lock.withLock {
            going -= 1
            last = .now
        }
    }

    var busy: Bool { lock.withLock { going > 0 } }

    /// How long nothing live has been recognised.
    func quiet(for time: Duration) -> Bool { lock.withLock { going == 0 && (last.map { ContinuousClock.now - $0 >= time } ?? true) } }

    /// What to call when live sound begins, until the next one is set. False when it has begun already, and then nothing is set.
    func whenBegins(_ stop: (@Sendable () -> Void)?) -> Bool {
        lock.withLock {
            self.stop = stop != nil && going > 0 ? nil : stop
            return stop == nil || going == 0
        }
    }
}

/// Lens without a relay: the sound the glasses kept while the phone was away, turned into text on the phone, oldest first.
///
/// The sound stays where it is until its text is saved (`KeptText`). Live sound goes first: old sound waits for a quiet moment,
/// and is dropped half-way, to be done again later, when somebody speaks. It asks for no answer and makes no card.
actor KeptSound {
    /// A backlog of up to this many seconds is done at once.
    static let atOnce = 15.0 * 60
    /// Of a longer one, this many seconds in any hour while the phone is on its battery. On the charger there is no limit.
    static let anHour = 10.0 * 60
    /// From here on the glasses are said to be nearly full.
    static let nearlyFull = 0.8
    /// How long nothing live was recognised before old sound is begun.
    static let afterLive = Duration.seconds(5)
    /// After a stretch that failed: how long until it is fetched and tried again, twice as long each time, up to the last.
    static let tryAgain = 60.0, tryAgainAtMost = 1800.0
    /// A pause between words that ends a line.
    static let pause = 1.0
    /// Shorter than this there is no word in it.
    static let shortest = 0.4

    struct Parts: Sendable {
        var recogniser: @Sendable (String) async throws -> any Recogniser
        var settings: @Sendable () -> PhoneMind.Settings
        var live: LiveTurn
        /// Somebody is speaking to the glasses just now.
        var talking: @Sendable () async -> Bool = { false }
        var charging: @Sendable () async -> Bool
        /// The iPhone is locked: that nothing was heard is not believed then.
        var locked: @Sendable () async -> Bool = { false }
        /// Lens works without a relay.
        var here: @Sendable () async -> Bool = { true }
        var listening: @Sendable () async -> Bool = { true }
        var now: @Sendable () -> Date = { Date() }
        var afterLive = KeptSound.afterLive
        /// Adds to the lines of a stretch what is known of its sound, and marks what is television or radio once they are saved (`MediaEar`).
        var scene: @Sendable ([KeptText.Line], KeptStretch) async -> [KeptText.Line] = { lines, _ in lines }
        var media: MediaEar?
        var told: @Sendable (KeptState) async -> Void = { _ in }
    }

    private let parts: Parts
    private let text: KeptText
    private(set) var state = KeptState()
    private var working = false
    /// Stretches that failed one after another, when it may be tried again, and whether the iPhone was locked then.
    private var failed: (times: Int, until: Date, locked: Bool)?

    init(_ parts: Parts, text: KeptText) {
        (self.parts, self.text) = (parts, text)
    }

    /// Whether more may be done now.
    static func may(long: Bool, charging: Bool, lastHour: Double) -> Bool { charging || !long || lastHour < anHour }

    /// Does what may be done now, until there is no more, or something is in the way. What is in the way is in `state`.
    func work(_ sources: [any KeptSource], amount: @Sendable () async throws -> KeptAmount) async {
        guard !working else { return }
        working = true
        defer { working = false }
        // The next of each source, held so that a stretch put off is not fetched again.
        var ahead: [Int: KeptStretch] = [:]
        do {
            while true {
                try Task.checkCancellation()
                guard await parts.here() else { return }
                state.amount = try await amount()
                state.done = (try? text.done(since: Calendar.current.startOfDay(for: parts.now()))) ?? 0
                if state.amount.seconds > Self.atOnce { text.long = true }
                if state.amount.seconds <= 0 {
                    text.long = false
                    return await tell(nil)
                }
                guard await parts.listening() else { return await tell(.listeningOff) }
                let charging = await parts.charging()
                guard Self.may(long: text.long, charging: charging, lastHour: try text.done(since: parts.now() - 3600, onBattery: true)) else { return await tell(.charger) }
                // Asked before anything is fetched: that costs the glasses' battery.
                let settings = parts.settings()
                let recogniser: any Recogniser
                do { recogniser = try await parts.recogniser(settings.language) } catch { return await tell(.cannot(error.localizedDescription)) }
                if let failed, parts.now() < failed.until {
                    // Unlocked since, which may have been all that was wrong.
                    guard failed.locked, await !parts.locked() else { return await tell(state.held) }
                }
                await tell(nil)
                for (at, source) in sources.enumerated() where ahead[at] == nil {
                    ahead[at] = try await source.next()
                }
                // What nobody knows the time of comes first.
                guard let (at, stretch) = ahead.min(by: { ($0.value.began ?? .distantPast, $0.key) < ($1.value.began ?? .distantPast, $1.key) }) else {
                    // Only what is damaged or was not to be kept was left.
                    state.amount.seconds = 0
                    text.long = false
                    return await tell(nil)
                }
                // The other source may have had some of it.
                guard try !text.touches(stretch) else {
                    ahead[at] = nil
                    continue
                }
                let words: [HeardWord]
                do {
                    guard let heard = try await hear(stretch, by: recogniser, settings) else { continue }
                    words = heard
                    failed = nil
                } catch let error where !(error is CancellationError) {
                    OnPhoneLog.note("kept sound: \(Int(stretch.seconds)) s could not be turned into text")
                    let times = (failed?.times ?? 0) + 1
                    failed = (times, parts.now() + min(Self.tryAgain * pow(2, Double(times - 1)), Self.tryAgainAtMost), await parts.locked())
                    return await tell(.cannot(error.localizedDescription))
                }
                let lines = await parts.scene(Self.lines(words, stretch, now: parts.now()), stretch)
                try text.save(stretch, lines, finished: parts.now(), battery: !charging)
                if let ear = parts.media, let last = lines.last { _ = try? text.judgeMedia(at: last.at, by: ear) }
                OnPhoneLog.note("kept sound: \(Int(stretch.seconds)) s turned into text")
                ahead[at] = nil
                try await sources[at].letGo(stretch)
            }
        } catch is CancellationError {
        } catch let error as KeptProblem {
            await tell(.cannot(error.words))
        } catch {
            await tell(.link)
        }
    }

    private func tell(_ held: KeptState.Held?) async {
        state.held = held
        await parts.told(state)
    }

    /// Waits while live sound needs the link or the recogniser.
    func giveWay() async throws {
        while true {
            try Task.checkCancellation()
            if !parts.live.busy, await !parts.talking() { return }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    /// The words in it, or nil when live sound came in between.
    private func hear(_ stretch: KeptStretch, by recogniser: any Recogniser, _ settings: PhoneMind.Settings) async throws -> [HeardWord]? {
        guard stretch.seconds >= Self.shortest else { return [] }
        while true {
            try await giveWay()
            if parts.live.quiet(for: parts.afterLive) { break }
            try await Task.sleep(for: min(parts.afterLive, .milliseconds(200)))
        }
        // Nothing heard is looked at once more: a recogniser that was cut short says nothing either.
        for _ in 0..<2 {
            let job = Task {
                try await OnPhoneSpeech.hear(HeardSentence(number: 0, samples: stretch.samples, began: stretch.began ?? .distantPast), by: recogniser,
                                             language: settings.language, vocabulary: [settings.phrase] + settings.terms, within: .seconds(90)).words
            }
            guard parts.live.whenBegins({ job.cancel() }) else {
                job.cancel()
                return nil
            }
            defer { _ = parts.live.whenBegins(nil) }
            do {
                let words = try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
                if words.contains(where: { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) { return words }
            } catch {
                try Task.checkCancellation()
                // Live sound took the recogniser: this is done again in the next quiet moment.
                if job.isCancelled { return nil }
                throw error
            }
        }
        if await parts.locked() { throw KeptProblem("Unlock this iPhone for it.") }
        return []
    }

    /// The words as lines, each with the time it was said: a line ends at a pause or a full stop.
    static func lines(_ words: [HeardWord], _ stretch: KeptStretch, now: Date) -> [KeptText.Line] {
        split(words).map { .init(at: (stretch.began ?? now - stretch.seconds) + $0.start, text: $0.text, sure: stretch.began != nil && stretch.sure, late: true) }
    }

    static func split(_ words: [HeardWord]) -> [HeardLine] {
        var made: [HeardLine] = []
        var line: [HeardWord] = []
        func close() {
            let heard = HeardLine(words: line)
            line = []
            if !heard.text.isEmpty { made.append(heard) }
        }
        for word in words {
            if let last = line.last, word.start - last.end >= pause || last.text.trimmingCharacters(in: .whitespaces).last.map({ ".?!".contains($0) }) == true { close() }
            line.append(word)
        }
        close()
        return made
    }
}
