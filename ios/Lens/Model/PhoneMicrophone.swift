import AVFoundation
import UIKit

/// The phone's microphone, for the glasses, which have none: one spoken prompt at a time, a
/// stream to translate as people talk, or every sentence for the cards that come up by
/// themselves. Audio goes only to the relay on the desktop.
///
/// There is one microphone and one sentence being gathered at a time. A prompt or a translation
/// takes it from the cards, which start again when it is done.
///
/// iOS lets an app keep a microphone it is using when the phone locks, but not take one up from
/// the background. So with "Keep the microphone ready" on, Lens holds it the whole time and
/// throws away what it hears until something is started from the glasses.
@MainActor
final class PhoneMicrophone: GlassesVoice {
    static let shared = PhoneMicrophone()

    private enum Ending { case stopped, cancelled }

    /// Hold the microphone while Lens is in the background, so the glasses can start listening
    /// with the phone locked. On unless switched off.
    static var keepReady: Bool {
        get { (UserDefaults.standard.object(forKey: "micReady") as? Bool ?? true) && !endedLens }
        set {
            UserDefaults.standard.set(newValue, forKey: "micReady")
            // Switching it on by hand is a decision to try again.
            if newValue { UserDefaults.standard.set(false, forKey: "micEndedLens") }
            Task { await shared.hold() }
        }
    }

    /// Lens did not outlive its last attempt to take the microphone up, so it no longer does that
    /// by itself: an app that ends each time it opens cannot be used at all.
    static var endedLens: Bool { UserDefaults.standard.bool(forKey: "micEndedLens") }

    /// Call once as Lens opens, before anything takes the microphone.
    static func checkLastRun() {
        let store = UserDefaults.standard
        guard store.bool(forKey: "micTaking") else { return }
        store.set(false, forKey: "micTaking")
        store.set(true, forKey: "micEndedLens")
        LinkJournal.note("Lens ended while taking the microphone last time, so it is not held ready")
    }

    /// The language being translated from, as its two letters, or "auto" to let the desktop guess.
    static var spokenLanguage: String {
        get { UserDefaults.standard.string(forKey: "translateFrom") ?? "auto" }
        set { UserDefaults.standard.set(newValue, forKey: "translateFrom") }
    }

    private var live: LiveMicrophone?
    private var ending: Ending?
    private var listening = false
    private var translation: Task<Void, Never>?
    /// A translation is taking the microphone up and has not started yet.
    private var preparing = false
    /// The sentence a translation was last shown for, and the last one whose finished form arrived.
    private var shownSentence = 0
    private var finishedSentence = 0
    /// Drafts sent and not yet answered, how many have been sent, and the last one shown.
    private var draftsOut = 0
    private var draftsSent = 0
    private var draftShown = 0
    /// How far into the sentence being said the last draft was taken.
    private var draftAt = 0.0
    /// The first draft goes once this much is held, about half a second of speech after the quiet
    /// kept in front of it, and another follows every `draftEvery` seconds.
    private static let firstDraft = 0.9
    private static let draftEvery = 0.5
    /// The draft on the lens, by itself, or "" when a finished line is there.
    private var draftText = ""
    /// A finished line that came after the next sentence had begun to show: kept in front of
    /// that sentence's drafts, with what was heard under it, and the sentence it is in front of.
    private var carried = ""
    private var carriedHeard = ""
    private var carriedBefore = 0
    /// About what the glasses show of a translation before cutting it short: four lines.
    private static let lensHolds = 150
    private var failures = 0
    private var cards: Task<Void, Never>?
    /// The microphone a voice sample is being recorded from, while one is.
    private var sampling: LiveMicrophone?
    private var samplePreparing = false
    /// Since when every sentence heard has gone to the desktop for cards, or nil when none are.
    private(set) var cardsSince: Date?
    private var observers: [NSObjectProtocol] = []

    private var wanted: Bool { (Self.keepReady && GlassesLink.shared.enabled) || wantsCards }
    private var wantsCards: Bool { ProactiveCards.shared.on && !Self.endedLens }
    private var busy: Bool { listening || preparing || translation != nil || sampling != nil }
    /// Something asked for is using a microphone, or about to: a question, a translation, a voice sample.
    var asked: Bool { busy || samplePreparing }

    /// The glasses' microphone took the listening over (`GlassesEars`), or gave it back. Taken
    /// over, the phone's own is let go; whatever was listening takes up the other by itself.
    func sourceChanged(glasses: Bool) async {
        if glasses, let held = live {
            held.stop()
            live = nil
            if !MeetingRecorder.shared.recordingPhone {
                try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            }
        }
        await hold()
    }

    private init() {
        let centre = NotificationCenter.default
        // Coming to the front, and the end of a call or Siri, are the moments iOS lets the
        // microphone be taken up again.
        for name in [UIApplication.didBecomeActiveNotification, AVAudioSession.interruptionNotification,
                     AVAudioSession.mediaServicesWereResetNotification] {
            observers.append(centre.addObserver(forName: name, object: nil, queue: .main) { _ in
                Task { @MainActor in await PhoneMicrophone.shared.hold() }
            })
        }
    }

    private var taking = false

    /// Take the microphone up, or let it go, to match the setting. Safe to call at any time.
    func hold() async {
        // One at a time: opening Lens asks twice at once.
        guard !taking else { return }
        taking = true
        defer { taking = false }
        // A translation under way wants it back as much as the setting does.
        if wanted || translation != nil {
            if live?.running != true, (try? await take()) == nil, UIApplication.shared.applicationState != .active {
                LinkJournal.note("the microphone could not be taken up in the background")
            }
        } else if !busy {
            release()
        }
        matchCards()
    }

    /// Whether Lens is holding the microphone, so nothing else here should end the audio session.
    var holding: Bool { live?.running == true }

    /// The running microphone, started if it is not.
    private func take() async throws -> LiveMicrophone {
        // The glasses' own microphone, while it is the one listening.
        if let glasses = await GlassesEars.shared.microphone(asked: asked) { return glasses }
        if let live, live.running { return live }
        Crumbs.mark("microphone: asking leave")
        guard await AVAudioApplication.requestRecordPermission() else {
            throw RNLink.Failure("Lens is not allowed to use the microphone.")
        }
        // Someone else here may have taken it up while leave was being asked.
        if let live, live.running { return live }
        live?.stop()
        let microphone = LiveMicrophone()
        // Marked until the microphone has run for a few seconds, so that if this ends Lens the
        // next opening knows why.
        UserDefaults.standard.set(true, forKey: "micTaking")
        defer {
            Task {
                try? await Task.sleep(for: .seconds(4))
                UserDefaults.standard.set(false, forKey: "micTaking")
            }
        }
        do {
            // A meeting or all-day listening already holds the audio session; leave it as it is.
            if MeetingRecorder.shared.phase == .idle {
                Crumbs.mark("microphone: audio session")
                let session = AVAudioSession.sharedInstance()
                try session.setCategory(.playAndRecord, mode: .default, options: [.mixWithOthers, .defaultToSpeaker, .allowBluetoothA2DP])
                try session.setActive(true)
            }
            try microphone.start()
            Crumbs.mark("microphone: running")
        } catch {
            live = nil
            let front = UIApplication.shared.applicationState == .active
            LinkJournal.note("the microphone could not be taken (\(front ? "Lens in front" : "Lens in the background")): \(error.localizedDescription) [\((error as NSError).domain) \((error as NSError).code)]")
            // iOS does not let an app in the background start using the microphone.
            throw RNLink.Failure(UIApplication.shared.applicationState == .active
                ? "The phone's microphone is busy."
                : "Open Lens on your phone to use its microphone.")
        }
        live = microphone
        return microphone
    }

    /// Done with it: keep it if it is to stay ready, else give it back.
    private func release() {
        live?.capture(false)
        GlassesEars.shared.ears.capture(false)
        guard !wanted else { return }
        live?.stop()
        live = nil
        if MeetingRecorder.shared.phase == .idle {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    // MARK: One thing said

    func listen() async throws -> String {
        guard !busy, !samplePreparing else { throw RNLink.Failure("The phone is already listening.") }
        listening = true
        defer {
            listening = false
            matchCards()
        }
        pauseCards()
        let microphone = try await take()
        microphone.capture(true)
        ending = nil
        var total = 0.0
        var now = microphone.moment
        // Until the speaker has paused, nobody has spoken for a while, or someone ends it.
        while ending == nil {
            try? await Task.sleep(for: .milliseconds(100))
            total += 0.1
            now = microphone.moment
            if (now.spoke && now.quiet >= 1.6) || (!now.spoke && total >= 8) || total >= 40 || !microphone.running { break }
        }
        let how = ending
        ending = nil
        let audio = microphone.wav(clear: true)
        release()
        if how == .cancelled { throw CancellationError() }
        // A press to stop means "that was it", even if it was said too quietly to register.
        guard now.spoke || how == .stopped else {
            LinkJournal.note("heard nobody speak: nothing stood out from the room")
            return ""
        }
        guard let relay = Relay.current else { throw RelayError.badURL }
        return try await relay.transcribe(audio, type: "audio/wav")
    }

    func stop() async { ending = .stopped }

    /// Asked for from the glasses' menu: keep nothing heard for a while, or with 0 listen again.
    func pauseListening(minutes: Int) async { ListeningPause.shared.pause(minutes: minutes) }

    func cancel() async { ending = .cancelled }

    // MARK: A voice sample

    /// How a voice sample is coming along.
    struct Sample: Sendable {
        /// Seconds recorded so far.
        let seconds: Double
        /// How loud it is now, from 0 (silence) to 1.
        let level: Double
        /// False once a call, Siri or something else has taken the microphone away.
        let running: Bool
    }

    /// Start recording a sample of someone's voice, for the desktop to learn it by. It takes the
    /// microphone from the cards the way a prompt does, and keeps the quiet between words too.
    /// End it with `endSample`, which gives the microphone back.
    func beginSample() async throws {
        guard !busy, !samplePreparing else {
            throw RNLink.Failure("The microphone is busy with the glasses. Try again when that is done.")
        }
        samplePreparing = true
        defer { samplePreparing = false }
        pauseCards()
        let microphone: LiveMicrophone
        do {
            microphone = try await take()
        } catch {
            matchCards()
            throw error
        }
        microphone.capture(true, whole: true)
        sampling = microphone
        UIApplication.shared.isIdleTimerDisabled = true
        LinkJournal.note("voice sample started")
    }

    /// The sample being recorded, or nil when none is.
    var sample: Sample? {
        guard let sampling else { return nil }
        let now = sampling.moment
        return Sample(seconds: now.seconds, level: Double(min(max((now.level + 60) / 45, 0), 1)), running: sampling.running)
    }

    /// Stop recording the sample and hand it over as a WAV file, or nil if none was being
    /// recorded. Cards start again. Safe to call when nothing is being recorded.
    @discardableResult
    func endSample() -> Data? {
        guard let microphone = sampling else { return nil }
        sampling = nil
        UIApplication.shared.isIdleTimerDisabled = false
        let audio = microphone.wav(clear: true)
        LinkJournal.note("voice sample ended")
        // The one it was recorded from may have been replaced after an interruption.
        if microphone !== live { microphone.capture(false) }
        release()
        matchCards()
        return audio
    }

    // MARK: Translation

    /// Translate as people talk: the sentence so far is sent twice a second while it is being
    /// said, and once more, whole, when the speaker pauses. A draft does not wait for the one
    /// before it to be answered; an answer that comes back after a later one is dropped.
    func startTranslating(line: @escaping @Sendable (String, String) -> Void) async throws {
        guard translation == nil else { return }
        guard !listening, sampling == nil, !samplePreparing else { throw RNLink.Failure("The phone is already listening.") }
        preparing = true
        defer { preparing = false }
        pauseCards()
        let microphone: LiveMicrophone
        do {
            microphone = try await take()
        } catch {
            preparing = false
            matchCards()
            throw error
        }
        microphone.capture(true)
        shownSentence = 0
        finishedSentence = 0
        draftsOut = 0
        draftsSent = 0
        draftShown = 0
        draftAt = 0
        draftText = ""
        carried = ""
        failures = 0
        let from = Self.spokenLanguage
        // With Lens in front the phone stays awake for as long as it is translating.
        UIApplication.shared.isIdleTimerDisabled = true
        LinkJournal.note("translation started (\(UIApplication.shared.applicationState == .active ? "Lens in front" : "Lens in the background"))")
        translation = Task { [weak self] in
            await self?.sentences(from: microphone, what: "translation", lost: { misses in
                // Said on the glasses: silence there must never mean the phone gave up quietly.
                guard misses == 3 else { return }
                line("", UIApplication.shared.applicationState == .active
                    ? "The phone's microphone was taken by something else."
                    : "The phone's microphone stopped. Open Lens on the phone.")
            }, growing: { microphone, number, seconds in
                // Two out at once at most: with the desktop out of reach they would only pile up.
                guard let self, self.draftsOut < 2, seconds >= Self.firstDraft, seconds - self.draftAt >= Self.draftEvery else { return }
                // Still talking: show what there is so far.
                self.draftAt = seconds
                self.draftsOut += 1
                self.draftsSent += 1
                let order = self.draftsSent
                let audio = microphone.wav(clear: false)
                Task {
                    let result = try? await Relay.current?.translate(audio, from: from, partial: true)
                    self.draftsOut -= 1
                    guard let result, !result.english.isEmpty, number > self.finishedSentence, number >= self.shownSentence,
                          order > self.draftShown else { return }
                    self.draftShown = order
                    self.shownSentence = number
                    self.draftText = result.english
                    // The finished line before it stays in front for as long as the lens has room for both.
                    if self.carriedBefore != number || self.carried.count + 1 + result.english.count > Self.lensHolds {
                        self.carried = ""
                    }
                    line(self.carried.isEmpty ? result.heard : self.carriedHeard,
                         self.carried.isEmpty ? result.english : self.carried + " " + result.english)
                }
            }, ended: { audio, number, seconds in
                guard let self else { return }
                self.draftAt = 0
                Task {
                    LinkJournal.note("sentence \(number) ended (\(String(format: "%.1f", seconds)) s)")
                    guard let result = try? await Relay.current?.translate(audio, from: from, partial: false) else {
                        LinkJournal.note("sentence \(number): the desktop did not answer")
                        // Said on the glasses, so silence is never mistaken for nothing being said.
                        self.failures += 1
                        if self.failures == 2 {
                            LinkJournal.note("translation could not reach the desktop")
                            line("", "Cannot reach the desktop. Is Tailscale on?")
                        }
                        return
                    }
                    self.failures = 0
                    self.finishedSentence = max(self.finishedSentence, number)
                    guard !result.english.isEmpty else { return }
                    guard number >= self.shownSentence else {
                        // The next sentence is already on the lens. Rather than be lost, the finished
                        // line goes in front of that sentence's draft, if the two fit together.
                        guard number == self.shownSentence - 1, !self.draftText.isEmpty,
                              result.english.count + 1 + self.draftText.count <= Self.lensHolds else { return }
                        self.carried = result.english
                        self.carriedHeard = result.heard
                        self.carriedBefore = number + 1
                        line(result.heard, result.english + " " + self.draftText)
                        return
                    }
                    self.shownSentence = number
                    self.carried = ""
                    self.draftText = ""
                    line(result.heard, result.english)
                }
            })
        }
    }

    func stopTranslating() async {
        guard let running = translation else { return }
        UIApplication.shared.isIdleTimerDisabled = false
        LinkJournal.note("translation stopped")
        running.cancel()
        await running.value
        translation = nil
        release()
        matchCards()
    }

    // MARK: Sentences

    /// Watches the microphone until cancelled and hands over each sentence as it ends: its audio,
    /// its number and how long it ran. `growing` is called while one is still being said. Both
    /// translation and cards are cut this way.
    ///
    /// A call, Siri or a change of headphones stops the microphone. It is taken up again here;
    /// `lost` is told how many tries in a row have failed, and 0 once it is back.
    private func sentences(
        from first: LiveMicrophone, what: String,
        lost: (Int) -> Void,
        growing: (LiveMicrophone, Int, Double) -> Void,
        ended: (Data, Int, Double) -> Void
    ) async {
        var microphone = first
        var sentence = 1
        var misses = 0
        while !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(100))
            if Task.isCancelled { return }
            if !microphone.running {
                // The glasses' microphone taking over from the phone's is not a loss: it is said
                // as what it is.
                let handedOver = GlassesEars.shared.listening != nil
                if misses == 0, !handedOver { LinkJournal.note("\(what) lost the microphone") }
                // After a few tries with Lens in the background it is left to `hold()`, which
                // is called at the moments iOS lets the microphone be taken up again.
                let again: LiveMicrophone?
                if let glasses = GlassesEars.shared.listening {
                    again = glasses
                } else if let held = live, held.running {
                    again = held
                } else if misses < 3 || UIApplication.shared.applicationState == .active {
                    again = try? await take()
                } else {
                    again = nil
                }
                if Task.isCancelled { return }
                guard let again else {
                    misses += 1
                    lost(misses)
                    try? await Task.sleep(for: .seconds(1))
                    continue
                }
                misses = 0
                microphone = again
                microphone.capture(true)
                lost(0)
                LinkJournal.note(handedOver ? "\(what): the glasses' microphone took over from the phone's" : "\(what) took the microphone up again")
            }
            let now = microphone.moment
            guard now.spoke else { continue }
            if now.endsSentence {
                if microphone === GlassesEars.shared.ears { GlassesEars.shared.sentenceCut() }
                ended(microphone.wav(clear: true), sentence, now.seconds)
                sentence += 1
            } else {
                growing(microphone, sentence, now.seconds)
            }
        }
    }

    // MARK: Cards

    /// The switch for cards changed.
    func cardsSwitched() {
        matchCards()
        if !ProactiveCards.shared.on, !busy { release() }
    }

    /// Start or stop sending sentences for cards, to match the switch and what else is going on.
    /// Safe to call at any time.
    private func matchCards() {
        guard wantsCards, !busy else {
            pauseCards()
            return
        }
        guard cards == nil else { return }
        cards = Task { [weak self] in await self?.runCards() }
    }

    /// Stop gathering sentences for cards. Whatever takes the microphone next starts it afresh.
    private func pauseCards() {
        cards?.cancel()
        cards = nil
        cardsSince = nil
        ProactiveCards.shared.microphone(listening: false, problem: nil)
    }

    private func runCards() async {
        let microphone: LiveMicrophone
        do {
            microphone = try await take()
        } catch {
            guard !Task.isCancelled else { return }
            // Tried again by `hold()`: when Lens comes to the front, or a call ends.
            cards = nil
            ProactiveCards.shared.microphone(listening: false, problem: error.localizedDescription)
            return
        }
        guard !Task.isCancelled else { return }
        microphone.capture(true)
        cardsSince = Date()
        ProactiveCards.shared.microphone(listening: true, problem: nil)
        LinkJournal.note("cards started (\(UIApplication.shared.applicationState == .active ? "Lens in front" : "Lens in the background"))")
        await sentences(from: microphone, what: "cards", lost: { misses in
            self.cardsSince = misses == 0 ? Date() : nil
            ProactiveCards.shared.microphone(
                listening: misses == 0,
                problem: misses < 3 ? nil : "The phone's microphone stopped. Open Lens to start it again.")
        }, growing: { _, _, _ in
        }, ended: { audio, _, _ in
            // From the glasses: which of it was loud enough there to be the wearer's own speech.
            ProactiveCards.shared.sentence(audio, own: GlassesEars.shared.ears.own(of: audio))
        })
    }
}
