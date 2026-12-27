import Foundation
import Observation
import UIKit

/// Listening through the glasses' own microphone.
///
/// While the glasses are connected and capturing, what they hear is what Lens listens to: it is
/// read a block at a time (`GlassesAudio`), turned back into sound, and given to a
/// `LiveMicrophone` that cuts it into sentences exactly as the phone's is cut. So the cards, the
/// day's transcript and "Hey Claude" work as they did, from the glasses' sound, and the phone's
/// microphone is let go. When the glasses stop answering for a few seconds (out of reach, an
/// older firmware, an update), the phone's microphone takes over again by itself, and gives way
/// again when they are back.
///
/// What the glasses recorded while the phone was not reading (it was away, or Lens was closed)
/// is older sound: it goes to the day's transcript with the time it was recorded, and to nothing
/// else. A card about something said forty minutes ago would only be noise.
@MainActor
@Observable
final class GlassesEars {
    static let shared = GlassesEars()

    /// Listening through the glasses is new and unproven on the device: it is off until it is
    /// switched on in Maintenance, and while it is off the glasses are never asked to capture.
    var allowed = UserDefaults.standard.bool(forKey: "glassesEars.allowed") {
        didSet {
            UserDefaults.standard.set(allowed, forKey: "glassesEars.allowed")
            // On, the glasses are the only microphone listened to: the phone's is let go now and
            // is not taken up again when the glasses go quiet or out of reach.
            Task { await use(allowed ? .glasses : .phone) }
            // The first minute of what they hear goes to the desktop, to be looked at there.
            minuteDue = allowed
        }
    }

    enum Source: Equatable { case phone, glasses }

    /// Which microphone is being listened to now.
    private(set) var source = Source.phone
    /// What the glasses last said about their stream, while connected.
    private(set) var status: GlassesAudio.Status?
    /// The glasses are connected and their firmware has no stream to give.
    private(set) var unsupported = false
    /// Older blocks on the phone that the desktop does not have yet.
    private(set) var older = 0

    /// The glasses' sound, cut into sentences. `PhoneMicrophone` hands it out in place of the
    /// phone's own while `source` is the glasses.
    @ObservationIgnored let ears = LiveMicrophone(fed: true)

    /// How long the glasses may go without saying they are capturing before the phone's
    /// microphone takes over. In quiet no sound comes, so it is their answers that count.
    private static let patience: TimeInterval = 5
    /// A microphone test stops the capture for a few seconds and starts it again by itself.
    private static let testPatience: TimeInterval = 15

    @ObservationIgnored private let store: GlassesAudio.Store
    @ObservationIgnored private var reader: Task<Void, Never>?
    @ObservationIgnored private var watch: Task<Void, Never>?
    @ObservationIgnored private var aliveAt: Date?
    @ObservationIgnored private var testSince: Date?
    @ObservationIgnored private var switching = false
    /// Where the last live block ended, to tell how much quiet lies before the next.
    @ObservationIgnored private var last: (boot: UInt32, seq: UInt32, end: UInt32)?
    /// Opus carries on from block to block: the live blocks go through this one decoder in order.
    @ObservationIgnored private var decoder = GlassesAudio.Decoder()
    /// Where the rate asked of the glasses' Opus encoder is kept (kbit/s; unset means 24).
    nonisolated static let kbpsKey = "glassesOpusKbps"
    /// Set when the glasses are asked for Opus in place of ADPCM: a third as much to send and
    /// to keep, and many times the work for their processor while someone speaks. Off unless
    /// switched on: ADPCM is what the glasses use.
    nonisolated static let smallerKey = "glassesSmallerSound"
    /// The two battery trials: the glasses' processor at half pace while their display is off,
    /// and their radio asleep between its events. Each is on only until the glasses next
    /// restart: a restart is what a trial gone wrong looks like from here, so it ends them.
    nonisolated static let slowClockKey = "glassesSlowClock"
    nonisolated static let radioSleepKey = "glassesRadioSleep"
    /// The trials for folded glasses, which end the same way: a deeper rest while folded,
    /// and deep sleep once folded for ten minutes, with the processor's clock stopped as well
    /// if that is switched on.
    nonisolated static let deeperRestKey = "glassesDeeperRest"
    nonisolated static let deepSleepKey = "glassesDeepSleep"
    nonisolated static let deepClockKey = "glassesDeepSleepClock"
    nonisolated static let deepSleepMinutes = 10
    /// A test of ship mode was asked for in Maintenance and has not been sent yet.
    @ObservationIgnored private var shipTestWanted = false
    /// The trial of the glasses' extra memory, which ends the same way.
    nonisolated static let extraMemoryKey = "glassesExtraMemoryTrial"
    /// The start of the glasses the trials were switched on in (their `boot` number).
    nonisolated static let trialBootKey = "glassesPowerTrialBoot"
    /// Why the trials were last switched off by Lens, for Maintenance.
    private(set) var trialNote: String?
    @ObservationIgnored private var waitedOut = false
    @ObservationIgnored private var late: Task<Void, Never>?
    /// Fetches what the glasses kept on their own storage while the phone was away.
    @ObservationIgnored private var stored: Task<Void, Never>?
    @ObservationIgnored private var sendingLate = false
    @ObservationIgnored private var grace = UIBackgroundTaskIdentifier.invalid
    @ObservationIgnored private var graceEnd: Task<Void, Never>?

    /// What "Send a minute of what the glasses hear" is doing.
    enum Minute: Equatable {
        case idle
        /// Being collected: seconds so far.
        case collecting(Int)
        case sending
        case done(String)
        case failed(String)
    }

    private(set) var minute = Minute.idle
    /// The sound of that minute as the sentence finder was given it, and where its silence is.
    @ObservationIgnored private var sample: (sound: Data, gaps: [(at: Int, count: Int)], since: Date)?
    @ObservationIgnored private var minuteDue = false
    /// Counted for the phone's log, a line a minute.
    @ObservationIgnored private var tally = Tally()

    private struct Tally {
        var since = Date()
        var blocks = 0
        var samples = 0
        var squares = 0.0
        var peak = 0
        var sentences = 0
        /// Frames (20 ms) that came with a mark, and those marked loud enough to be the wearer's.
        var marked = 0
        var own = 0
    }

    /// The most that is sent: a minute, which is what the desktop takes at once.
    private static let minuteSamples = 60 * GlassesAudio.rate
    /// When little is said the glasses send little: it is sent after this long whatever there is.
    private static let minuteWait: TimeInterval = 90

    private init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        store = GlassesAudio.Store(folder: base.appendingPathComponent("glasses-audio", isDirectory: true))
        store.adopt()
        older = store.waiting().count
        if older > 0 { sendLate(after: .seconds(5)) }
        if allowed { Task { await use(.glasses) } }
    }

    /// Whether the glasses should be capturing: listening is on and not paused, or something was
    /// asked for from the glasses (a question, a translation) that needs a microphone now.
    private var wanted: Bool {
        allowed && ((ProactiveCards.shared.on && !ListeningPause.shared.isPaused) || PhoneMicrophone.shared.asked)
    }

    // MARK: The link

    /// The glasses are connected and signed in: start reading what they hear.
    func connected(_ session: GlassesSession) {
        reader?.cancel()
        status = nil
        unsupported = false
        last = nil
        let store = store
        reader = Task { [weak self] in
            let listener = GlassesAudio.Listener(
                wanted: { await GlassesEars.shared.wanted },
                kbps: { UserDefaults.standard.object(forKey: GlassesEars.kbpsKey) as? Int },
                codec: { UserDefaults.standard.bool(forKey: GlassesEars.smallerKey) ? GlassesAudio.opus : GlassesAudio.adpcm },
                power: {
                    (UserDefaults.standard.bool(forKey: GlassesEars.slowClockKey), UserDefaults.standard.bool(forKey: GlassesEars.radioSleepKey))
                },
                folded: {
                    let defaults = UserDefaults.standard
                    return (
                        defaults.bool(forKey: GlassesEars.deeperRestKey),
                        defaults.bool(forKey: GlassesEars.deepSleepKey) ? GlassesEars.deepSleepMinutes : 0,
                        defaults.bool(forKey: GlassesEars.deepClockKey) ? 2 : 1,
                        await GlassesEars.shared.takeShipTest()
                    )
                },
                memoryTrial: { UserDefaults.standard.bool(forKey: GlassesEars.extraMemoryKey) },
                status: { await GlassesEars.shared.told($0) },
                capturing: { await GlassesEars.shared.alive($0) },
                block: { await GlassesEars.shared.heard($0, live: $1, offset: $2) }
            )
            do {
                try await GlassesAudio.listen(session, store: store, to: listener)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                if (error as? RNLink.Failure) == GlassesAudio.unsupported {
                    self?.unsupported = true
                    LinkJournal.note("the glasses' firmware has no microphone stream; listening stays with the phone")
                }
                self?.status = nil
            }
        }
        // What the glasses kept on their own storage (while the phone was away, or while Lens
        // was not reading) comes by another road than the live blocks: see `GlassesStorage`.
        stored?.cancel()
        stored = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            while !Task.isCancelled {
                guard let count = try? await GlassesStorage.drain(session, store: store) else { return }
                if count > 0 {
                    LinkJournal.note("fetched \(count) blocks the glasses kept on their storage")
                    await self?.sendLate()
                }
                try? await Task.sleep(for: .seconds(60))
            }
        }
        if watch == nil {
            watch = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    await self?.check()
                    await self?.everySecond()
                }
            }
        }
    }

    /// The link dropped. The phone's microphone takes over once the glasses have been silent
    /// for the usual few seconds, so a moment's drop changes nothing.
    func disconnected() {
        reader?.cancel()
        reader = nil
        status = nil
    }

    private func told(_ now: GlassesAudio.Status) async {
        status = now
        trials(boot: now.boot)
        if now.why == "test" {
            // They take the listening up again by themselves when the test is done.
            let since = testSince ?? Date()
            testSince = since
            if source == .glasses, Date().timeIntervalSince(since) < Self.testPatience { aliveAt = Date() }
        } else {
            testSince = nil
        }
        await alive(now.capturing)
    }

    /// Ask the glasses, with the next word to them, to test ship mode once.
    func askShipTest() {
        shipTestWanted = true
    }

    private func takeShipTest() -> Bool {
        defer { shipTestWanted = false }
        return shipTestWanted
    }

    /// The battery trials end when the glasses restart: they come back with all off, and are
    /// not switched on again until someone does it in Maintenance.
    private func trials(boot: UInt32) {
        let defaults = UserDefaults.standard
        guard defaults.bool(forKey: Self.slowClockKey) || defaults.bool(forKey: Self.radioSleepKey)
            || defaults.bool(forKey: Self.deeperRestKey) || defaults.bool(forKey: Self.deepSleepKey)
            || defaults.bool(forKey: Self.extraMemoryKey)
        else {
            defaults.removeObject(forKey: Self.trialBootKey)
            return
        }
        guard let begun = defaults.object(forKey: Self.trialBootKey) as? Int else {
            defaults.set(Int(boot), forKey: Self.trialBootKey)
            trialNote = nil
            return
        }
        if begun != Int(boot) {
            defaults.set(false, forKey: Self.slowClockKey)
            defaults.set(false, forKey: Self.radioSleepKey)
            defaults.set(false, forKey: Self.deeperRestKey)
            defaults.set(false, forKey: Self.deepSleepKey)
            defaults.set(false, forKey: Self.extraMemoryKey)
            defaults.removeObject(forKey: Self.trialBootKey)
            trialNote = "The glasses restarted, so the battery trials were switched off. Send the glasses' log from here before switching one on again."
            LinkJournal.note("the glasses restarted: battery trials switched off")
        }
    }

    private func alive(_ capturing: Bool) async {
        guard capturing else { return }
        aliveAt = Date()
        if source != .glasses { await use(.glasses) }
    }

    private func check() async {
        guard source == .glasses, !allowed else { return }
        // Paused, the glasses are told to stop and say so: that is not them going away, and the
        // phone's microphone has nothing to listen for either.
        if !wanted, let status, status.why == nil, reader != nil { aliveAt = Date() }
        if aliveAt.map({ Date().timeIntervalSince($0) > Self.patience }) ?? true { await use(.phone) }
    }

    private func use(_ next: Source) async {
        guard source != next, !switching else { return }
        switching = true
        defer { switching = false }
        source = next
        let glasses = next == .glasses
        LinkJournal.note(glasses ? "listening through the glasses' microphone" : "listening through the phone's microphone again")
        ears.feeding(glasses)
        if !glasses { ears.capture(false) }
        // The day's recording leaves the phone's microphone alone, or takes it up again, first:
        // the audio session is its to hold.
        MeetingRecorder.shared.handOver(glasses)
        await PhoneMicrophone.shared.sourceChanged(glasses: glasses)
    }

    /// The glasses' microphone if it is the one being listened to. `asked` says something needs
    /// a microphone now (a question from the glasses during a pause): the glasses are told to
    /// capture for it, and are waited for a moment before the phone's is used instead.
    func microphone(asked: Bool) async -> LiveMicrophone? {
        if source == .glasses, ears.running { return ears }
        guard asked, reader != nil, let status, !status.capturing, status.why == nil else { return nil }
        for _ in 0..<20 {
            try? await Task.sleep(for: .milliseconds(100))
            if source == .glasses, ears.running { return ears }
        }
        return nil
    }

    /// The glasses' microphone, if it is running, without waiting for it.
    var listening: LiveMicrophone? { source == .glasses && ears.running ? ears : nil }

    // MARK: Sound

    private func heard(_ block: GlassesAudio.Block, live: Bool, offset: Int64) async {
        stayAwake()
        guard live else {
            older += 1
            sendLate(after: .seconds(3))
            return
        }
        await feed(block)
        store.remove(block, live: true)
    }

    /// Gives a live block to the sentence cutter, with the quiet that lies before it.
    private func feed(_ block: GlassesAudio.Block) async {
        let rate = GlassesAudio.rate
        tally.blocks += 1
        if minuteDue {
            minuteDue = false
            sendMinute()
        }
        if let last, last.boot == block.boot, block.seq == last.seq + 1, !block.gap {
            // The glasses record nothing while nobody speaks: the next block says how long that was.
            let quiet = Int(Int32(bitPattern: block.t0 &- last.end))
            if quiet > 0 { silence(min(quiet, 2000) * rate / 1000) }
        } else {
            // Something is missing before this block, so whatever was being said ends here.
            silence(rate)
        }
        await settle()
        let stretches = decoder.decode(block)
        // Which 20 ms were loud enough at the glasses to be the wearer's own speech, where they said.
        let own = decoder.own
        var sounds = 0
        if let own {
            tally.marked += own.reduce(0) { $0 + $1.count }
            tally.own += own.reduce(0) { $0 + $1.count(where: { $0 }) }
        }
        for stretch in stretches {
            switch stretch {
            case .sound(_, let samples):
                let marks = own?[sounds]
                sounds += 1
                // Two frames at a time: the pace the cutter follows the room's level at.
                var at = 0
                while at < samples.count {
                    let end = min(at + 2 * GlassesAudio.frameSamples, samples.count)
                    let frame = at / GlassesAudio.frameSamples
                    sound(Array(samples[at..<end]), own: marks.map { Array($0[min(frame, $0.count)..<min(frame + 2, $0.count)]) })
                    at = end
                    await settle()
                }
            case .quiet(_, let frames):
                silence(min(frames * GlassesAudio.frameMs, 2000) * rate / 1000)
                await settle()
            }
        }
        last = (block.boot, block.seq, block.t0 &+ UInt32(GlassesAudio.span(block)))
    }

    /// Sound for the sentence finder, counted and (for a minute, when asked) kept on the way.
    private func sound(_ chunk: [Int16], own: [Bool]? = nil) {
        ears.add(chunk, own: own)
        tally.samples += chunk.count
        for value in chunk {
            tally.squares += Double(value) * Double(value)
            tally.peak = max(tally.peak, abs(Int(value)))
        }
        guard sample != nil, sample!.sound.count / 2 < Self.minuteSamples else { return }
        chunk.withUnsafeBufferPointer { sample!.sound.append(UnsafeBufferPointer(start: UnsafeRawPointer($0.baseAddress)?.assumingMemoryBound(to: UInt8.self), count: chunk.count * 2)) }
    }

    /// Time the glasses recorded nothing in, as the sentence finder is told of it.
    private func silence(_ count: Int) {
        ears.quiet(count)
        guard count > 0, sample != nil, sample!.sound.count / 2 < Self.minuteSamples else { return }
        sample!.gaps.append((sample!.sound.count / 2, count))
        sample!.sound.append(Data(count: count * 2))
    }

    /// A sentence was cut from the glasses' sound and sent on.
    func sentenceCut() {
        tally.sentences += 1
    }

    // MARK: What the glasses hear, for looking at

    /// Keep the next minute of what the glasses hear, as the sentence finder gets it, and send
    /// it to the desktop, which keeps it beside the microphone tests.
    func sendMinute() {
        guard sample == nil, minute != .sending else { return }
        sample = (Data(), [], Date())
        minute = .collecting(0)
    }

    private func everySecond() async {
        if let kept = sample {
            let have = kept.sound.count / 2
            minute = .collecting(have / GlassesAudio.rate)
            if have >= Self.minuteSamples || Date().timeIntervalSince(kept.since) >= Self.minuteWait {
                sample = nil
                await send(kept.sound, gaps: kept.gaps)
            }
        }
        guard Date().timeIntervalSince(tally.since) >= 60 else { return }
        let last = tally
        tally = Tally()
        // Nothing is said about a minute in which the glasses were not what was listened to.
        guard allowed || source == .glasses || last.blocks > 0 else { return }
        let seconds = Double(last.samples) / Double(GlassesAudio.rate)
        let level = { (power: Double) in power > 0 ? String(format: "%.0f dB", 10 * log10(power / (32768.0 * 32768.0))) : "nothing" }
        LinkJournal.note("listening, the last minute: through the \(source == .glasses ? "glasses" : "phone"), \(last.blocks) blocks read from the glasses, "
            + String(format: "%.1f s of sound, ", seconds) + "\(last.sentences) sentences cut, level mean \(level(last.samples > 0 ? last.squares / Double(last.samples) : 0)) "
            + "peak \(level(Double(last.peak) * Double(last.peak)))" + (last.marked > 0 ? ", \(last.own) of \(last.marked) frames marked loud enough to be the wearer's own speech (by loudness)" : "") + (status.map { $0.capturing ? "" : ", the glasses not capturing (\($0.why ?? "not asked"))" } ?? ", no word from the glasses"))
    }

    private func send(_ sound: Data, gaps: [(at: Int, count: Int)]) async {
        guard !sound.isEmpty else {
            minute = .failed("The glasses sent no sound in that time, so there is nothing to send. Their log says why: send it from here.")
            LinkJournal.note("a minute of the glasses' microphone was asked for and no sound came")
            return
        }
        guard let relay = Relay.current else {
            minute = .failed("Set your desktop's address in Settings first.")
            return
        }
        minute = .sending
        let perMs = GlassesAudio.rate / 1000
        // The desktop takes a few hundred of these; a minute has far fewer.
        let places = gaps.prefix(400).map { "\($0.at / perMs)+\($0.count / perMs)" }.joined(separator: ",")
        do {
            let kept = try await GlassesMicTest.sendStream(sound, gaps: places, version: GlassesLink.shared.firmware, to: relay.base)
            let silent = gaps.reduce(0) { $0 + $1.count } / GlassesAudio.rate
            let made = kept.transcribed == false ? "it could not be transcribed there" : kept.words > 0 ? "speech found" : "no speech found"
            minute = .done(String(format: "%.0f s sent, %d s of it silence the glasses left out: ", kept.seconds, silent) + made)
            LinkJournal.note(String(format: "%.0f s of the glasses' microphone went to the desktop, ", kept.seconds) + "\(kept.words) words")
        } catch {
            minute = .failed(error.localizedDescription)
        }
    }

    /// Sound can arrive faster than it was spoken. Whoever takes the sentences looks ten times
    /// a second, so when one has ended it is given a moment to be taken before more is added
    /// to it; once for each sentence, so a listener that does not take it holds nothing up.
    private func settle() async {
        var now = ears.moment
        guard now.spoke else {
            waitedOut = false
            return
        }
        guard now.endsSentence, !waitedOut else { return }
        for _ in 0..<16 {
            try? await Task.sleep(for: .milliseconds(25))
            now = ears.moment
            if !now.spoke { return }
        }
        waitedOut = true
    }

    // MARK: Older sound, for the day's transcript

    private func sendLate(after wait: Duration) {
        late?.cancel()
        late = Task { [weak self] in
            try? await Task.sleep(for: wait)
            guard !Task.isCancelled else { return }
            await self?.sendLate()
        }
    }

    /// Sends what is waiting, oldest first, a piece of up to a minute at a time. A piece goes
    /// from the phone's disk only when the desktop has answered for it.
    private func sendLate() async {
        guard !sendingLate else { return }
        sendingLate = true
        defer {
            sendingLate = false
            older = store.waiting().count
        }
        while !Task.isCancelled {
            let kept = store.waiting()
            older = kept.count
            guard let first = kept.first else { return }
            var blocks: [GlassesAudio.Block] = []
            for file in kept.prefix(400) where file.boot == first.boot {
                if let block = store.block(file) {
                    blocks.append(block)
                } else {
                    try? FileManager.default.removeItem(at: file.url)
                }
            }
            guard let piece = GlassesAudio.piece(from: blocks), piece.blocks > 0 else { continue }
            let used = blocks.prefix(piece.blocks)
            let seconds = Double(piece.samples.count) / Double(GlassesAudio.rate)
            // Without the glasses' clock set against the phone's there is no saying when it was.
            let began = (store.memory.offsets[GlassesAudio.Store.key(first.boot)] ?? GlassesStorage.offset(of: first.boot, in: store.folder))
                .map { Date(timeIntervalSince1970: Double($0 + Int64(piece.at)) / 1000) }
            var keep = seconds >= 0.4 && ProactiveCards.shared.on
            if let began {
                // Recorded during a pause the glasses never heard of, or too long ago to place.
                if ListeningPause.shared.covered(from: began, to: began.addingTimeInterval(seconds)) { keep = false }
                if began.timeIntervalSinceNow < -14 * 86_400 || began.timeIntervalSinceNow > 60 { keep = false }
            } else {
                keep = false
            }
            if keep, let began {
                guard let relay = Relay.current, let id = MeetingRecorder.shared.listeningID else {
                    return sendLate(after: .seconds(60))
                }
                stayAwake()
                do {
                    _ = try await relay.uploadLate(GlassesAudio.wav(piece.samples), to: id, at: began, known: ProactiveCards.shared.namedOnly,
                                                   own: GlassesAudio.ownQuery(piece.own))
                    LinkJournal.note(String(format: "sent %.0f s the glasses kept from earlier", seconds))
                } catch {
                    // Out of reach: it stays on the phone and is tried again. Refused: it is let go.
                    if (error as? RelayError)?.isTemporary != false { return sendLate(after: .seconds(60)) }
                }
            }
            for block in used { store.remove(block, live: false) }
        }
    }

    // MARK: In the background

    /// With the phone's microphone let go, Lens runs in the background only for the moments iOS
    /// gives it when the glasses send something. This asks for a little longer each time, so
    /// what was just read can be sent on.
    private func stayAwake() {
        if grace == .invalid {
            grace = UIApplication.shared.beginBackgroundTask(withName: "Glasses audio") {
                Task { @MainActor in GlassesEars.shared.letGo() }
            }
        }
        graceEnd?.cancel()
        graceEnd = Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            if !Task.isCancelled { self?.letGo() }
        }
    }

    private func letGo() {
        guard grace != .invalid else { return }
        UIApplication.shared.endBackgroundTask(grace)
        grace = .invalid
    }

    // MARK: For Maintenance

    /// One line on which microphone is listening and how the glasses' stream is doing.
    var line: String {
        let which = source == .glasses ? "The glasses'" : "The phone's"
        guard let status else {
            return which + (unsupported ? "; the glasses' firmware has none to give" : "") + (older > 0 ? ", \(older) older blocks to send" : "")
        }
        var parts = [which, "\(status.waiting + older) blocks waiting", "\(status.lost) lost", "\(status.overruns) overruns",
                     String(format: "reader %.1f%%, encoder %.1f%%", Double(status.reader) / 10, Double(status.encoder) / 10)]
        if let codec = status.codec { parts.append(codec == 2 ? "Opus \(status.kbps ?? 0) kbit/s" : "ADPCM") }
        parts.append(status.push ? "sent as made" : "asked for block by block")
        if let why = status.why { parts.insert("not capturing (\(why))", at: 1) }
        return parts.joined(separator: ", ")
    }
}
