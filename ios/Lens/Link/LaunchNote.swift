import Foundation

/// The first line of each start of Lens in its journal: which version it is, and why it was started, as far as that can be told.
struct LaunchNote: Codable, Sendable, Equatable {
    var version = ""
    /// When this iPhone was last started, by its own count, in seconds since 1970.
    var phoneStarted = 0.0

    /// What iOS says of this start.
    struct Reason: Sendable, Equatable {
        /// iOS started it for the glasses (a connection it held was answered).
        var forGlasses = false
        /// iOS started it for the place.
        var forPlace = false
        /// Not on the screen.
        var background = false
        /// The settings can be read: the iPhone was unlocked since it was started.
        var unlocked = true
        /// The last opening ended before it had settled.
        var trouble = false
    }

    /// `last` is what the start before this one left, nil at the first.
    func words(after last: LaunchNote?, _ why: Reason) -> String {
        var parts: [String] = []
        if why.forGlasses { parts.append("by iOS for the glasses") }
        if why.forPlace { parts.append("by iOS for the location") }
        if parts.isEmpty { parts.append(why.background ? "in the background, iOS does not say for what" : "opened on the screen") }
        if !why.unlocked { parts.append("before the first unlock") }
        if let last, why.unlocked {
            if last.version != version {
                parts.append("the first start of this version, after \(last.version)")
            } else if abs(last.phoneStarted - phoneStarted) > 120 {
                parts.append("the iPhone was started again since the last time")
            } else {
                parts.append("same version and the iPhone kept running, so iOS or the user had ended Lens")
            }
        }
        if why.trouble { parts.append("the last opening went wrong, so nothing is started by itself") }
        return "Lens \(version) started: " + parts.joined(separator: "; ")
    }
}
