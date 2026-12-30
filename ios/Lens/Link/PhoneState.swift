import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// The phone's own battery and clock, as the glasses are told of them again during the day.
struct PhoneState: Sendable, Equatable {
    var battery: Int
    var charging: Bool

    /// How things stand on this phone; nil where that is not known.
    @MainActor static func now() -> PhoneState? {
        #if canImport(UIKit)
        let level = UIDevice.current.batteryLevel
        guard level >= 0 else { return nil }
        return PhoneState(battery: Int((level * 100).rounded()), charging: [.charging, .full].contains(UIDevice.current.batteryState))
        #else
        return nil
        #endif
    }

    /// What was last told, and when; and what is worth telling now.
    struct Told {
        var state: PhoneState
        var at: Date
        var clock: Date
        var offset: Int

        /// The battery: once it has moved by five, charging began or ended, or half an hour went by.
        func wantsState(_ now: PhoneState, at time: Date) -> Bool {
            now.charging != state.charging || abs(now.battery - state.battery) >= 5
                || (now.battery != state.battery && min(now.battery, state.battery) <= 10) || time.timeIntervalSince(at) >= 1800
        }

        /// The clock: every hour, and at once when the phone is in another time zone or changed to
        /// or from summer time.
        func wantsClock(at time: Date, offset: Int) -> Bool {
            offset != self.offset || abs(time.timeIntervalSince(clock)) >= 3600
        }
    }
}
