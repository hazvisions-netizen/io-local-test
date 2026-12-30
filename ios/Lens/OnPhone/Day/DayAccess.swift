import Foundation

/// What iOS lets Lens do with Apple Reminders or with the calendar, and what is said when that is not enough. There is
/// always something said: a list that cannot be read must not look like an empty one, nor an old one like a fresh one.
enum DayAccess: String, Sendable, Equatable {
    case full
    /// Lens may add, and not read. iOS offers this for the calendar only; it is understood for both.
    case addOnly
    case refused
    /// By a company or by Screen Time: the wearer cannot change it.
    case restricted
    case notAsked

    enum Thing: String, Sendable {
        case reminders = "Reminders", calendar = "Calendar"
        /// What the page in iOS Settings is called.
        var page: String { self == .calendar ? "Calendars" : "Reminders" }
    }

    /// For Lens: what is wrong and what to do about it, or nil when nothing is.
    func problem(_ thing: Thing) -> String? {
        let way = "Settings > Privacy & Security > \(thing.page) > Lens"
        return switch self {
        case .full: nil
        case .addOnly: "Lens may add to \(thing.rawValue) but not read it, so your glasses cannot show it. Choose Full Access in \(way)."
        case .refused: "Lens may not use \(thing.rawValue). Allow it in \(way)."
        case .restricted: "This iPhone does not let Lens use \(thing.rawValue): it is set so by Screen Time or by whoever manages the phone."
        case .notAsked: "Lens has not been given access to \(thing.rawValue) yet. Tap Allow access."
        }
    }

    /// For the lens.
    func mark(_ thing: Thing) -> String { self == .full ? "" : "\(thing.rawValue): no access" }
    static func old(_ thing: Thing) -> String { "\(thing.rawValue): not up to date" }
}
