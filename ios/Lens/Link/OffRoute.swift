import Foundation

/// The wearer has left the route: when a new one is asked for, and what is said until there is one.
struct OffRoute: Equatable {
    /// Metres from the route that count as off it, and this many fixes running.
    static let far = 60.0
    static let enough = 4
    /// Seconds a new route may take before it is given up, and between one try and the next.
    static let limit = 10.0
    static let between = 10.0

    enum Step: Equatable {
        /// On the route: guide as ever.
        case guide
        /// Off it: say `words`, and ask for a new route now if `plan`.
        case away(plan: Bool)
    }
    enum Trouble: Equatable {
        /// No answer, or none in time.
        case network
        /// Apple answered that there is no way.
        case noWay
    }

    private var strays = 0
    private(set) var away = false
    private var planning = false
    private var endedAt: Date?
    private var trouble: Trouble?

    var words: String {
        switch trouble {
        case nil: "Off route. Finding a new one."
        case .network: "Off route. No network."
        case .noWay: "Off route. No way found from here."
        }
    }

    /// Where the wearer is now, `off` metres from the route.
    mutating func fix(off: Double, at now: Date) -> Step {
        strays = off > Self.far ? strays + 1 : 0
        if strays == 0 {
            // Back on it: the old route is good again, whatever is still being asked.
            (away, trouble) = (false, nil)
            return .guide
        }
        guard away || strays >= Self.enough else { return .guide }
        away = true
        guard !planning, endedAt.map({ now.timeIntervalSince($0) >= Self.between }) ?? true else { return .away(plan: false) }
        planning = true
        return .away(plan: true)
    }

    /// A new route came. Returns whether it is wanted: not once the wearer is back on the old one.
    mutating func found() -> Bool {
        let wanted = away
        self = OffRoute()
        return wanted
    }

    mutating func failed(_ why: Trouble, at now: Date) {
        planning = false
        endedAt = now
        if away { trouble = why }
    }
}

/// Where the wearer was being led, on the phone's disk, so that a route outlasts Lens: in no backup,
/// and forgotten when it ends or half an hour after it was last under way.
struct TripMemory {
    struct Trip: Codable, Equatable {
        var name: String
        var lat: Double
        var lon: Double
        /// When it was last under way.
        var seen: Date
    }

    static let lasts: TimeInterval = 1800
    let folder: URL
    private var file: URL { folder.appendingPathComponent("trip.json") }

    init(folder: URL = KeptFolder.base.appendingPathComponent("trip", isDirectory: true)) { self.folder = folder }

    func save(_ trip: Trip) {
        try? KeptFolder.make(folder)
        try? JSONEncoder().encode(trip).write(to: file, options: KeptFolder.writing)
    }

    /// The one to go on with. An older one is forgotten.
    func trip(now: Date = Date()) -> Trip? {
        guard let data = try? Data(contentsOf: file), let trip = try? JSONDecoder().decode(Trip.self, from: data) else { return nil }
        guard abs(now.timeIntervalSince(trip.seen)) < Self.lasts else {
            forget()
            return nil
        }
        return trip
    }

    func forget() { try? FileManager.default.removeItem(at: file) }
}
