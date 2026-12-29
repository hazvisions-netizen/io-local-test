import Foundation

/// The switches Lens keeps on the phone, each with the value it has before anyone has touched
/// it. A fresh install, and an install from before a switch had a stored value, both start
/// from these; a value the wearer has set is always kept.
struct LensDefault: Sendable, Equatable {
    let key: String
    /// What it is until it is switched by hand.
    let comes: Bool

    func value(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: key) as? Bool ?? comes
    }

    func set(_ on: Bool, in defaults: UserDefaults = .standard) {
        defaults.set(on, forKey: key)
    }
}

enum LensDefaults {
    // What the glasses are used for every day: on as it comes.

    /// "Listen all day": cards, the day's transcript and "Hey Claude" are this one switch.
    static let listenAllDay = LensDefault(key: "proactiveCards", comes: true)
    /// "Only with the glasses": nothing heard is kept or sent while the glasses are away.
    static let onlyWithGlasses = LensDefault(key: "listenWithGlassesOnly", comes: true)

    // Trials, each of which costs battery or can make the glasses restart: off as they come,
    // and switched off again by Lens when the glasses restart (`GlassesEars.trials`).

    static let slowClock = LensDefault(key: "glassesSlowClock", comes: false)
    static let radioSleep = LensDefault(key: "glassesRadioSleep", comes: false)
    static let deeperRest = LensDefault(key: "glassesDeeperRest", comes: false)
    static let deepSleep = LensDefault(key: "glassesDeepSleep", comes: false)
    static let deepSleepClock = LensDefault(key: "glassesDeepSleepClock", comes: false)

    static let everyday = [listenAllDay, onlyWithGlasses]
    static let trials = [slowClock, radioSleep, deeperRest, deepSleep, deepSleepClock]
}
