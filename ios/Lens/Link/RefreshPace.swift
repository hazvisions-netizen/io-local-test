import Foundation

/// How often the relay is asked for news when nobody asked for it. The dashboard on the glasses
/// asks by itself each time it comes on, so between its uses a look now and then is enough: it
/// keeps what is shown first from being old, and costs the phone's radio little.
struct RefreshPace {
    /// The wearer did something this lately: the display is likely on.
    var awake: Duration = .seconds(120)
    /// Between looks otherwise.
    var resting: Duration = .seconds(300)

    private(set) var used: ContinuousClock.Instant?
    private(set) var asked: ContinuousClock.Instant?

    /// The wearer did something on the glasses, or they have just connected.
    mutating func use(_ now: ContinuousClock.Instant) { used = now }

    /// The relay is being asked, for whatever reason.
    mutating func ask(_ now: ContinuousClock.Instant) { asked = now }

    /// Whether a tick of the clock is worth a request.
    func due(_ now: ContinuousClock.Instant) -> Bool {
        guard let asked, let used else { return true }
        return now - used < awake || now - asked >= resting
    }
}

/// What the relay last said, kept so that it can say in a word that nothing is different.
final class GlanceMemory: @unchecked Sendable {
    static let shared = GlanceMemory()
    private let lock = NSLock()
    private var held: (from: String, feed: GlanceFeed)?

    /// The mark of what is held from this relay.
    func mark(from relay: String) -> String? {
        lock.withLock { held.flatMap { $0.from == relay ? $0.feed.mark : nil } }
    }

    /// What the answer stands for: itself, or what is held when it says that is still so. Nil
    /// when it says so of something not held: it has to be asked again, whole.
    func take(_ answer: GlanceFeed, from relay: String) -> GlanceFeed? {
        lock.withLock {
            if answer.same == true {
                guard let held, held.from == relay, held.feed.mark == answer.mark else {
                    self.held = nil
                    return nil
                }
                return held.feed
            }
            held = answer.mark == nil ? nil : (relay, answer)
            return answer
        }
    }
}
