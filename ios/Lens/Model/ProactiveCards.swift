import Foundation
import Observation

/// Cards that come up by themselves: with the switch on, every sentence the phone hears goes to
/// the desktop as it ends, and now and then one comes back with a card, an answer, a correction,
/// something to do or to remember, which is shown on the glasses at once.
///
/// `PhoneMicrophone` cuts the sentences; this sends them and shows what comes back. Sentences
/// are sent without waiting for the one before, a few at a time, and what comes back is shown in
/// the order it was said.
@MainActor
@Observable
final class ProactiveCards {
    static let shared = ProactiveCards()

    struct Card: Equatable, Sendable {
        let text: String
        let kind: GlassesWire.LiveKind
        let at: Date
    }

    private static let key = "proactiveCards"

    var on: Bool = UserDefaults.standard.bool(forKey: ProactiveCards.key) {
        didSet {
            guard on != oldValue else { return }
            UserDefaults.standard.set(on, forKey: Self.key)
            if !on {
                for sentence in waiting { outcomes[sentence.number] = .leftOut }
                waiting = []
                settle()
                problem = nil
            }
            PhoneMicrophone.shared.cardsSwitched()
            // One switch: on keeps the day as well, off stops keeping it.
            if on {
                MeetingRecorder.shared.keepListening()
            } else if MeetingRecorder.shared.listeningID != nil {
                Task { await MeetingRecorder.shared.stop() }
            }
        }
    }

    private static let namedKey = "namedVoicesOnly"

    /// Keep only what named voices say, for cards and for all-day listening: the desktop leaves
    /// out the television and strangers.
    var namedOnly: Bool = UserDefaults.standard.bool(forKey: ProactiveCards.namedKey) {
        didSet {
            guard namedOnly != oldValue else { return }
            UserDefaults.standard.set(namedOnly, forKey: Self.namedKey)
        }
    }

    private static let glassesKey = "listenWithGlassesOnly"

    /// Keep nothing that is heard while the glasses are not connected, cards and all-day listening
    /// alike: the phone alone, with the glasses left behind, sends nothing to the desktop.
    var withGlassesOnly: Bool = UserDefaults.standard.bool(forKey: ProactiveCards.glassesKey) {
        didSet {
            guard withGlassesOnly != oldValue else { return }
            UserDefaults.standard.set(withGlassesOnly, forKey: Self.glassesKey)
        }
    }

    /// Whether what is heard now may leave the phone: not while the wearer has paused listening,
    /// and with "Only with the glasses" not while they are away.
    var mayKeep: Bool { !ListeningPause.shared.isPaused && (!withGlassesOnly || GlassesLink.shared.withWearer) }

    /// The wearer paused listening: sentences heard but not yet sent stay on the phone.
    func pauseBegan() {
        for sentence in waiting { outcomes[sentence.number] = .leftOut }
        waiting = []
        settle()
    }

    /// The last card that came up, and when.
    private(set) var latest: Card?
    /// When a sentence was last heard and understood, card or no card.
    private(set) var lastHeard: Date?
    /// Why no cards are coming, when that is so.
    private(set) var problem: String?
    /// The microphone is gathering sentences now. Off while a prompt or a translation has it.
    private(set) var listening = false

    /// At most this many sentences are with the desktop at once, and this many more wait their
    /// turn. Beyond that the oldest waiting is left out: a card about it would come too late.
    private static let atOnce = 3
    private static let mayWait = 2

    private struct Sentence {
        let number: Int
        let audio: Data
        /// The all-day listening session it was said in, which the desktop then adds it to.
        let meeting: String?
        /// Where in it the wearer was speaking, by how loud it was at the glasses, if they said.
        var own: String?
    }

    private enum Outcome {
        case reply(Relay.Proactive, meeting: String?)
        case failed(RelayError)
        case leftOut
    }

    private var count = 0
    private var waiting: [Sentence] = []
    private var sent = 0
    private var outcomes: [Int: Outcome] = [:]
    private var next = 1
    private var failures = 0
    /// When a sentence last failed to reach the desktop or the day's transcript.
    private var missedAt: Date?

    private init() {}

    // MARK: From the microphone

    func microphone(listening: Bool, problem: String?) {
        if self.listening != listening { self.listening = listening }
        if let problem {
            self.problem = problem
        } else if listening, self.problem != nil, failures == 0 {
            self.problem = nil
        }
    }

    /// One finished sentence, as a WAV file.
    func sentence(_ audio: Data, own: String? = nil) {
        // One that began before a pause ended holds words said during it.
        guard on, mayKeep, !ListeningPause.shared.touchedSentence else { return }
        count += 1
        waiting.append(Sentence(number: count, audio: audio, meeting: MeetingRecorder.shared.listeningID, own: own))
        while waiting.count > Self.mayWait {
            outcomes[waiting.removeFirst().number] = .leftOut
            LinkJournal.note("cards: the desktop is behind, a sentence was left out")
        }
        pump()
    }

    /// Whether everything said since `since` has reached the all-day transcript by way of the
    /// cards, so that the recording of the same stretch need not be sent as well. Any doubt,
    /// and the answer is no: a stretch sent twice is better than one lost.
    func fed(since: Date) -> Bool {
        guard on, let began = PhoneMicrophone.shared.cardsSince, began <= since else { return false }
        if let missedAt, missedAt >= since { return false }
        return true
    }

    // MARK: To the desktop and back

    private func pump() {
        while sent < Self.atOnce, !waiting.isEmpty {
            let sentence = waiting.removeFirst()
            sent += 1
            Task {
                let outcome: Outcome
                do {
                    guard let relay = Relay.current else { throw RelayError.badURL }
                    outcome = .reply(try await relay.proactive(sentence.audio, meeting: sentence.meeting, known: self.namedOnly, own: sentence.own), meeting: sentence.meeting)
                } catch {
                    outcome = .failed(error as? RelayError ?? .unreachable)
                }
                self.sent -= 1
                self.outcomes[sentence.number] = outcome
                self.settle()
                self.pump()
            }
        }
        settle()
    }

    /// Takes what has come back, in the order it was said, as far as there are no gaps.
    private func settle() {
        while let outcome = outcomes.removeValue(forKey: next) {
            next += 1
            switch outcome {
            case .leftOut:
                missedAt = Date()
            case .failed(let error):
                missedAt = Date()
                failures += 1
                // One sentence lost on the way is not worth a word; two running, or a refusal, is.
                if failures >= 2 || !error.isTemporary { problem = error.localizedDescription }
            case .reply(let reply, let meeting):
                failures = 0
                problem = nil
                // Left out on purpose, not lost: nothing to show, and no need to send its audio again.
                if reply.ignored == true { continue }
                let heard = reply.heard ?? ""
                if !heard.isEmpty, meeting != nil, reply.kept != true { missedAt = Date() }
                show(reply)
            }
        }
    }

    private func show(_ reply: Relay.Proactive) {
        guard on, reply.ignored != true else { return }
        if let heard = reply.heard, !heard.isEmpty {
            lastHeard = Date()
            // The first name only: the line on the glasses is narrow.
            let who = reply.speaker?.split(separator: " ").first.map(String.init) ?? ""
            GlassesLink.shared.post(.live(kind: .heard, text: who.isEmpty ? heard : "\(who): \(heard)"))
            if reply.kept == true { MeetingRecorder.shared.heardByCards(heard) }
        }
        if let text = reply.card, !text.isEmpty {
            let kind: GlassesWire.LiveKind = switch reply.kind {
            case "task": .task
            case "reminder": .reminder
            default: .card
            }
            latest = Card(text: text, kind: kind, at: Date())
            GlassesLink.shared.post(.live(kind: kind, text: text))
            // And for a moment on whichever page of the dashboard the wearer is looking at.
            GlassesLink.shared.post(.note(text))
        }
        // While listening all day, the desktop's other lines and reminders come this way too.
        for line in reply.pushes ?? [] { MeetingRecorder.shared.post(line) }
        for timer in reply.timers ?? [] { _ = Timers.shared.take(timer) }
        if let found = reply.reminders, !found.isEmpty {
            Task {
                for item in found { await RemindersBridge.shared.add(item) }
                await RemindersBridge.shared.sync()
            }
        }
        // Something is being looked up, or written into Reminders: its result comes when it is ready
        // and does not hold up the sentences after it.
        if let pending = reply.pending {
            Task {
                guard let more = try? await Relay.current?.proactiveLater(pending) else { return }
                self.show(more)
            }
        }
    }
}
