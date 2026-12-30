import Foundation

/// When to say that the link to the glasses has been gone for a while: "Lens lost the glasses. Open Lens to bring them back."
///
/// The notification is given to iOS the moment the link ends, to be shown later, and taken back when the glasses answer. iOS
/// shows it by itself, so it comes also when Lens is asleep or was ended by then, which is when it is needed.
struct LostGlassesRule: Codable, Sendable, Equatable {
    /// How long the link is down before anything is said.
    static let after: TimeInterval = 15 * 60
    /// At most one in this time.
    static let apart: TimeInterval = 24 * 3600
    static let words = "Lens lost the glasses. Open Lens to bring them back."

    /// When the one last given to iOS is shown, or was, if it has not been taken back before that.
    private(set) var shows: Date?
    /// Whether the glasses were open when they last said how they are. Folded, nobody misses them.
    private(set) var worn = false

    mutating func seen(worn: Bool) { self.worn = worn }

    /// The link ended. When to show it, if it is to be.
    mutating func down(at now: Date) -> Date? {
        guard worn else { return nil }
        // One is waiting already, or one was shown a short while ago.
        if let shows, now + Self.after < shows + Self.apart { return nil }
        shows = now + Self.after
        return shows
    }

    /// The glasses are back, or the link was switched off. Whether one was waiting and has to be taken back.
    mutating func back(at now: Date) -> Bool {
        guard let shows, shows > now else { return false }
        self.shows = nil
        return true
    }
}
