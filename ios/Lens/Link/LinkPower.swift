import Foundation

/// What a link does when Bluetooth on this phone goes off or comes back, or iOS starts its Bluetooth afresh.
enum LinkPower {
    /// `CBManagerState`, without CoreBluetooth, so that this can be tried where there is none.
    enum Radio: Sendable, Equatable { case on, off, resetting, unknown, unauthorized, unsupported }

    enum Step: Equatable, Sendable {
        case nothing
        /// Ask for the glasses, the ones known first.
        case connect
        /// Stay, with nothing asked for: it is asked for again once Bluetooth is on. `why` is for the screen.
        case wait(why: String)
        /// This link is over. `keep`: the glasses are asked for again by whoever comes next.
        case end(why: String, keep: Bool)
    }

    static let off = "Bluetooth is off."

    /// `asked`: this link has asked for the glasses. `linked`: it had them. `patient`: it is to wait as long as it takes, and
    /// not to say at once that Bluetooth is off.
    static func step(_ radio: Radio, asked: Bool, linked: Bool, patient: Bool) -> Step {
        switch radio {
        case .on: return asked ? .nothing : .connect
        case .unknown: return .nothing
        case .unauthorized: return .end(why: "Lens is not allowed to use Bluetooth. Turn it on in Settings > Lens.", keep: false)
        case .unsupported: return .end(why: "This device has no Bluetooth.", keep: false)
        case .off, .resetting:
            let why = radio == .off ? off : "Bluetooth on this iPhone is starting again."
            // What was signed in to is gone with the connection.
            return linked || !patient && radio == .off ? .end(why: why, keep: linked) : .wait(why: why)
        }
    }
}
