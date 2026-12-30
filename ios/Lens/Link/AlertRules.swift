import Foundation

/// When the phone's alerts show on the glasses, and how long a look keeps the dashboard up.
///
/// Kept on the glasses, like `OwnSettings`: Lens asks for them, changes them and shows what the
/// glasses answer. They hold only how alerts are shown, never a word of one.
struct AlertRules: Sendable, Equatable {
    /// Seconds an alert shows: 5, 7 or 10.
    var showSeconds = 7
    /// While what alerts are kept to the history on the glasses.
    var holdFor: Set<Occasion> = []
    var letCalls = false
    var letAlarms = false
    /// Alerts are also kept to the history between these two minutes of the day.
    var quiet = false
    var quietFrom = 22 * 60
    var quietTo = 7 * 60
    var look = Look.asItComes

    enum Occasion: UInt8, CaseIterable, Sendable {
        case meeting = 1, teleprompter = 2, navigation = 4, mirror = 8

        var words: String {
            switch self {
            case .meeting: "In a meeting"
            case .teleprompter: "With the teleprompter open"
            case .navigation: "While navigating"
            case .mirror: "While the mirror is on"
            }
        }
    }

    /// How long the dashboard stays after looking up.
    enum Look: UInt8, CaseIterable, Sendable {
        case s3 = 3, s5 = 5, s10 = 10, asItComes = 0, s15 = 15, untilDismissed = 255

        var words: String {
            switch self {
            case .asItComes: "12 s, as it comes"
            case .untilDismissed: "Until dismissed"
            default: "\(rawValue) s"
            }
        }
    }

    // MARK: On the link (`io-local-protocol/src/alerts.rs`)

    static let tag: UInt8 = 0x0C

    private static func ends(_ minute: Int) -> [UInt8] {
        let minute = UInt16(min(1439, max(0, minute)))
        return [UInt8(minute & 0xFF), UInt8(minute >> 8)]
    }

    /// The rules to be kept, or with none only the question. The glasses answer both.
    static func message(_ rules: AlertRules?, tag: UInt8 = tag) -> Data {
        guard let rules else { return Data([1, tag, 1, 0]) }
        let hold = rules.holdFor.reduce(UInt8(0)) { $0 | $1.rawValue }
        let through: UInt8 = (rules.letCalls ? 1 : 0) | (rules.letAlarms ? 2 : 0)
        return Data([1, tag, 1, 1, UInt8(rules.showSeconds), hold, through, rules.quiet ? 1 : 0]
            + ends(rules.quietFrom) + ends(rules.quietTo) + [rules.look.rawValue])
    }

    struct Answer: Sendable, Equatable {
        var rules: AlertRules
        /// How far up the wearer looks now, in degrees; nil when the glasses do not know.
        var head: Double?

        /// `nil` if it is not one.
        init?(_ payload: Data) {
            let bytes = [UInt8](payload)
            guard bytes.count >= 15, bytes[0] == 1, bytes[1] == AlertRules.tag, bytes[2] >= 1, bytes[3] == 2,
                  let look = Look(rawValue: bytes[12]) else { return nil }
            rules = AlertRules()
            rules.showSeconds = Int(bytes[4])
            rules.holdFor = Set(Occasion.allCases.filter { bytes[5] & $0.rawValue != 0 })
            rules.letCalls = bytes[6] & 1 != 0
            rules.letAlarms = bytes[6] & 2 != 0
            rules.quiet = bytes[7] != 0
            rules.quietFrom = Int(bytes[8]) | Int(bytes[9]) << 8
            rules.quietTo = Int(bytes[10]) | Int(bytes[11]) << 8
            rules.look = look
            let tenths = Int16(bitPattern: UInt16(bytes[13]) | UInt16(bytes[14]) << 8)
            head = tenths == .min ? nil : Double(tenths) / 10
        }
    }

    /// The angle to wake at for someone who looks up this far: a little below it, so that
    /// looking there again passes it. Nil if that is hardly up at all, and every glance would do.
    static func wakeAngle(lookingUp head: Double) -> Int? {
        let angle = Int((head - 2).rounded())
        return angle < 5 ? nil : min(58, angle)
    }
}

/// What Lens shows of them, as `OwnSettingsShown` does: a change shows at once, and what the
/// glasses answer takes its place.
struct AlertRulesShown: Sendable, Equatable {
    private(set) var rules: AlertRules?
    private var told: AlertRules?
    /// Whether these glasses have them; nil until they have been asked on this connection.
    private(set) var has: Bool?
    private(set) var turn = 0

    mutating func connected() { has = nil }

    mutating func changing(_ rules: AlertRules) {
        turn += 1
        self.rules = rules
    }

    mutating func answered(_ rules: AlertRules, turn: Int) {
        has = true
        told = rules
        if turn == self.turn { self.rules = rules }
    }

    /// The question was not answered: this firmware does not have them.
    mutating func unknown() { (has, told, rules) = (false, nil, nil) }

    mutating func failed(turn: Int) {
        if turn == self.turn { rules = told }
    }
}
