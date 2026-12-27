import SwiftUI
import UIKit

/// The microphone test that Maintenance starts: ask the glasses to record, fetch the clip they
/// made (or clips, if they say there are more), hand each to the desktop, and say what came of
/// it. Kept outside the screen so there is only ever one.
@MainActor
@Observable
final class MicTest {
    static let shared = MicTest()

    enum State: Equatable {
        case idle
        /// The glasses have been asked to record and have not answered yet.
        case asking
        /// The glasses are recording: the wearer talks now.
        case recording
        /// Clip `clip` (counted from 0) of `of` is coming from the glasses, 0 to 1.
        case fetching(clip: Int, of: Int, Double)
        /// Clip `clip` is with the desktop, which is keeping and transcribing it.
        case sending(clip: Int, of: Int)
        /// The two-microphone test: what the wearer should do now, which pass of how many, and
        /// how far the fetch of its clip has got (nil while recording).
        case pairs(say: String, pass: Int, of: Int, fetched: Double?)
        /// A line for each clip: what came of it, or why it could not be fetched or sent.
        case done([Outcome])
        /// The test did not start.
        case failed(String)
    }

    struct Outcome: Equatable, Identifiable {
        let id: Int
        let text: String
        let ok: Bool
    }

    private(set) var state = State.idle
    private var task: Task<Void, Never>?

    var running: Bool { task != nil }

    /// The two-microphone test: the left pickup beside each of the others in turn, first while
    /// the wearer talks, then while someone in front does and the wearer is silent.
    func startPairs(link: GlassesLink) {
        guard task == nil else { return }
        guard let relay = Relay.current else {
            state = .failed("Set your desktop's address in Settings first.")
            return
        }
        // Left twice once (it only shows how two channels arrive), the four real pairs twice.
        let passes = (0...4).map { ($0, "wearer") } + (1...4).map { ($0, "other") }
        state = .pairs(say: "Get ready to talk normally", pass: 0, of: passes.count, fetched: nil)
        UIApplication.shared.isIdleTimerDisabled = true
        task = Task { [weak self] in
            var outcomes: [Outcome] = []
            do {
                for (at, (pair, who)) in passes.enumerated() {
                    let say = who == "wearer" ? "Talk normally now" : "Stay silent: someone in front of you talks now"
                    if at == 5 {
                        // Time to hand over to the other person.
                        self?.state = .pairs(say: "Next: stay silent while someone in front of you talks", pass: at, of: passes.count, fetched: nil)
                        try await Task.sleep(for: .seconds(6))
                    }
                    self?.state = .pairs(say: say, pass: at, of: passes.count, fetched: nil)
                    do {
                        let wait = try await GlassesMicTest.start(try link.storageSession(), pair: pair)
                        try await Task.sleep(for: wait)
                        let clip = try await GlassesMicTest.pull(try link.storageSession(), clip: 0) { part in
                            Task { @MainActor in
                                if case .pairs(_, at, _, _) = self?.state {
                                    self?.state = .pairs(say: "You can stop", pass: at, of: passes.count, fetched: part)
                                }
                            }
                        }
                        let kept = try await GlassesMicTest.sendPair(clip, who: who, version: link.firmware, to: relay.base)
                        LinkJournal.note("a two-microphone test clip of \(clip.samples.count) bytes (pair \(pair)) went to the desktop")
                        outcomes.append(Outcome(id: at, text: GlassesMicTest.pairLine(kept, who: who), ok: true))
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        let name = GlassesMicTest.pairNames[pair]
                        outcomes.append(Outcome(id: at, text: "\(name): \(error.localizedDescription)", ok: false))
                        // Glasses that cannot do the first pass cannot do the rest.
                        if at == 0 { break }
                    }
                }
                self?.state = .done(outcomes)
            } catch {
                self?.state = outcomes.isEmpty ? .idle : .done(outcomes)
            }
            UIApplication.shared.isIdleTimerDisabled = false
            self?.task = nil
        }
    }

    func start(link: GlassesLink) {
        guard task == nil else { return }
        guard let relay = Relay.current else {
            state = .failed("Set your desktop's address in Settings first.")
            return
        }
        state = .asking
        UIApplication.shared.isIdleTimerDisabled = true
        task = Task { [weak self] in
            do {
                let wait = try await GlassesMicTest.start(try link.storageSession())
                self?.state = .recording
                try await Task.sleep(for: wait)
                var outcomes: [Outcome] = []
                // One clip, unless the first says the test has more.
                var count = 1
                var index = 0
                while index < count {
                    defer { index += 1 }
                    do {
                        let (index, of) = (index, count)
                        self?.state = .fetching(clip: index, of: of, 0)
                        let clip = try await GlassesMicTest.pull(try link.storageSession(), clip: index) { part in
                            Task { @MainActor in
                                if case .fetching(index, _, _) = self?.state { self?.state = .fetching(clip: index, of: of, part) }
                            }
                        }
                        count = max(count, clip.clips)
                        self?.state = .sending(clip: index, of: count)
                        let kept = try await GlassesMicTest.send(clip, version: link.firmware, to: relay.base)
                        LinkJournal.note("a microphone test clip of \(clip.samples.count) bytes went to the desktop")
                        outcomes.append(Outcome(id: index, text: GlassesMicTest.line(clip, kept), ok: true))
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        // Any other clip is still fetched and shown.
                        let which = count > 1 ? "Clip \(index + 1): " : ""
                        outcomes.append(Outcome(id: index, text: which + error.localizedDescription, ok: false))
                    }
                }
                self?.state = .done(outcomes)
            } catch is CancellationError {
                self?.state = .idle
            } catch {
                self?.state = .failed(error.localizedDescription)
            }
            UIApplication.shared.isIdleTimerDisabled = false
            self?.task = nil
        }
    }
}
