import Foundation

/// In place of the network: two addresses, each of which answers or does not, and a list of what was asked where.
private final class Doors: URLProtocol, @unchecked Sendable {
    enum Way { case answers, refuses, late, drops, holds }
    struct World {
        var ways: [String: Way] = [:]
        var asked: [String] = []
        var held: [Doors] = []
    }
    nonisolated(unsafe) static var world = World()
    static let lock = NSLock()

    static func lay(home: Way, away: Way) { lock.withLock { world = World(ways: ["192.168.1.20": home, "relay.example": away]) } }
    static func set(_ host: String, _ way: Way) { lock.withLock { world.ways[host] = way } }
    static var asked: [String] { lock.withLock { world.asked } }
    static func forget() { lock.withLock { world.asked = [] } }
    /// The connection of whoever still waits is lost.
    static func drop() {
        let held = lock.withLock { defer { world.held = [] }; return world.held }
        for one in held { one.client?.urlProtocol(one, didFailWithError: URLError(.networkConnectionLost)) }
    }
    static func waiting() async throws {
        for _ in 0..<200 {
            if lock.withLock({ !world.held.isEmpty }) { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw Failed(message: "no request arrived")
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url, let host = url.host() else { return }
        let way = Self.lock.withLock {
            Self.world.asked.append("\(host) \(url.path())")
            let way = Self.world.ways[host] ?? .refuses
            if way == .holds { Self.world.held.append(self) }
            return way
        }
        switch way {
        case .answers:
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(host.utf8))
            client?.urlProtocolDidFinishLoading(self)
        case .refuses: client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
        case .late: client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
        case .drops: client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
        case .holds: break
        }
    }
    override func stopLoading() {}

    static var session: URLSession {
        let setup = URLSessionConfiguration.ephemeral
        setup.protocolClasses = [Doors.self]
        return URLSession(configuration: setup)
    }
}

private final class Held<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var kept: T
    init(_ value: T) { kept = value }
    var value: T { get { lock.withLock { kept } } set { lock.withLock { kept = newValue } } }
}

@MainActor func relayRouteTests() async {
    let home = URL(string: "https://192.168.1.20:8460")!, away = URL(string: "https://relay.example:8460")!
    let both = RelayAddress.Pair(home: home, away: away)
    let web = Doors.session
    let clock = Held(Date(timeIntervalSince1970: 1_800_000_000))

    /// The tries of an address are played by the same doors, and written down as "try".
    func route(_ pair: RelayAddress.Pair, allowed: Held<Bool> = Held(true)) -> (RelayRoute, Held<[String]>) {
        let tries = Held<[String]>([])
        return (RelayRoute(addresses: { pair }, allowed: { allowed.value }, ask: { url, time in
            tries.value += ["\(url.host() ?? "") \(time)"]
            return Doors.lock.withLock { Doors.world.ways[url.host() ?? ""] } == .answers
        }, now: { clock.value }), tries)
    }
    /// Who answered, or nil when nobody did. As Lens does it, the request is made for the main address.
    func ask(_ route: RelayRoute, _ path: String = "/api/glance", _ method: String = "GET", base: URL? = nil) async -> String? {
        var request = URLRequest(url: URL(string: (base ?? away).absoluteString + path)!)
        request.httpMethod = method
        return (try? await RelayCall.data(for: request, body: method == "POST" ? Data("{}".utf8) : nil, in: web, by: route)).map { String(decoding: $0.0, as: UTF8.self) }
    }
    let atHome = "192.168.1.20", elsewhere = "relay.example"

    await test("two relay addresses: the one at home is used while it answers, tried once and shortly") {
        Doors.lay(home: .answers, away: .answers)
        let (route, tries) = route(both)
        for _ in 0..<5 { try expect(await ask(route) == atHome, "not at home") }
        try expect(tries.value == ["\(atHome) 1.5"], "\(tries.value)")
        try expect(Doors.asked.allSatisfy { $0 == "\(atHome) /api/glance" }, "\(Doors.asked)")
        try expect(route.standing == .init(place: .home, silent: false, answered: clock.value) && route.standing.words == "Using: at home", "\(route.standing)")
        // Just answered: coming to the front asks nothing. Later it does.
        route.front()
        try expect(await route.current() == .home && tries.value.count == 1, "\(tries.value)")
        clock.value += 60
        route.front()
        try expect(await route.current() == .home && tries.value.count == 2, "\(tries.value)")
    }

    await test("two relay addresses: home does not answer, so the other is used, and home is tried again only when the network changes") {
        Doors.lay(home: .late, away: .answers)
        let (route, tries) = route(both)
        for _ in 0..<20 { try expect(await ask(route) == elsewhere, "not away") }
        try expect(tries.value.count == 1 && !Doors.asked.contains { $0.hasPrefix(atHome) }, "\(tries.value) \(Doors.asked)")
        try expect(route.standing.words == "Using: away" && route.standing.answered != nil, "\(route.standing)")
        Doors.set(atHome, .answers)
        try expect(await ask(route) == elsewhere, "tried by itself")
        route.networkChanged()
        try expect(await ask(route) == atHome && tries.value.count == 2, "back at home: \(tries.value)")
        // No network at all: nothing is tried until there is one.
        route.networkChanged(online: false)
        _ = await ask(route)
        try expect(tries.value.count == 2, "tried with no network")
        route.networkChanged()
        _ = await route.current()
        try expect(tries.value.count == 3, "\(tries.value)")
    }

    await test("two relay addresses: neither answers, which is said, and each try costs one request and one short look at home") {
        Doors.lay(home: .late, away: .refuses)
        let (route, tries) = route(both)
        _ = await route.current()
        try expect(await ask(route) == nil && route.standing.words == "No relay answers", "\(route.standing)")
        try expect(Doors.asked == ["\(elsewhere) /api/glance"] && tries.value.count == 2, "\(Doors.asked) \(tries.value)")
        await route.look()
        try expect(route.standing.silent && tries.value.last == "\(elsewhere) 10.0", "\(tries.value)")
        Doors.set(elsewhere, .answers)
        try expect(await ask(route) == elsewhere && route.standing.words == "Using: away", "\(route.standing)")
        // The one away goes while home is there: once to the other.
        Doors.lay(home: .answers, away: .drops)
        try expect(await ask(route) == atHome && Doors.asked.count == 2, "\(Doors.asked)")
        // Home goes with nothing told of the network: to the other, and it stays there.
        Doors.lay(home: .refuses, away: .answers)
        try expect(await ask(route) == elsewhere && Doors.asked.count == 2, "\(Doors.asked)")
        try expect(await ask(route) == elsewhere && Doors.asked.count == 3, "\(Doors.asked)")
    }

    await test("two relay addresses: a request under way when the network changes goes to the other address, once") {
        Doors.lay(home: .answers, away: .answers)
        let (route, _) = route(both)
        _ = await route.current()
        // At home, and out of the door.
        Doors.set(atHome, .holds)
        let going = Task { await ask(route, "/api/meetings/m/audio?late=1&clip=one", "POST") }
        try await Doors.waiting()
        route.networkChanged()
        try expect(await going.value == elsewhere, "it was not taken over")
        try expect(Doors.asked == ["\(atHome) /api/meetings/m/audio", "\(elsewhere) /api/meetings/m/audio"], "\(Doors.asked)")
        // Away, and home again: the connection breaks.
        Doors.lay(home: .answers, away: .holds)
        let coming = Task { await ask(route) }
        try await Doors.waiting()
        Doors.drop()
        try expect(await coming.value == atHome, "not taken over at home")
        // Called off by whoever asked: it goes nowhere else.
        Doors.lay(home: .holds, away: .answers)
        let left = Task { await ask(route) }
        try await Doors.waiting()
        left.cancel()
        try expect(await left.value == nil && Doors.asked.count == 1, "\(Doors.asked)")
    }

    await test("two relay addresses: what must not be done twice is not sent twice, and the next one goes to the address that answers") {
        for path in ["/api/ask", "/api/proactive?clip=one", "/api/agents/a/prompt", "/api/meetings"] {
            Doors.lay(home: .answers, away: .answers)
            let (route, _) = route(both)
            _ = await route.current()
            Doors.set(atHome, .drops)
            try expect(await ask(route, path, "POST") == nil && Doors.asked.count == 1, "\(path): \(Doors.asked)")
            try expect(await ask(route, path, "POST") == elsewhere, "\(path) afterwards")
            // It never left the phone: then it may.
            Doors.lay(home: .answers, away: .answers)
            route.networkChanged()
            _ = await route.current()
            Doors.set(atHome, .refuses)
            try expect(await ask(route, path, "POST") == elsewhere, "\(path) that never left")
        }
        // Only slow: home still answers the short look, so it is not left.
        Doors.lay(home: .answers, away: .answers)
        let tries = Held(0)
        let route = RelayRoute(addresses: { both }, allowed: { true }, ask: { _, _ in tries.value += 1; return true }, now: { clock.value })
        _ = await route.current()
        Doors.set(atHome, .late)
        try expect(await ask(route) == nil && Doors.asked.count == 1 && route.standing.place == .home && !route.standing.silent, "\(Doors.asked) \(route.standing)")
    }

    await test("one relay address: nothing is tried and nothing is sent anywhere else, whatever happens") {
        for pair in [RelayAddress.Pair(home: home), .init(away: away)] {
            let main = pair.main!, name = main.host()!
            Doors.lay(home: .answers, away: .answers)
            let (route, tries) = route(pair)
            try expect(await ask(route, base: main) == name, name)
            Doors.set(name, .drops)
            clock.value += 1
            route.networkChanged()
            route.front()
            try expect(await ask(route, base: main) == nil && route.standing.words == "No relay answers", "\(route.standing)")
            try expect(Doors.asked.count == 2 && Doors.asked.allSatisfy { $0.hasPrefix(name) } && tries.value.isEmpty, "\(Doors.asked) \(tries.value)")
            Doors.set(name, .answers)
            try expect(await ask(route, base: main) == name && route.standing.words == (pair.home == nil ? "Using: away" : "Using: at home"), "\(route.standing)")
        }
        // Set to this phone alone, no relay is asked for anything.
        let (route, tries) = route(both, allowed: Held(false))
        route.networkChanged()
        route.front()
        await route.look()
        try expect(tries.value.isEmpty, "\(tries.value)")
        let none = RelayRoute(addresses: { .init() })
        try expect(none.standing == .init() && none.standing.words.isEmpty, "\(none.standing)")
    }

    await test("the one address of an earlier Lens goes into the field it belongs to, and is itself not changed") {
        let name = "lens-relay-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        RelayAddress.sort(in: defaults)
        try expect(defaults.object(forKey: RelayAddress.homeKey) == nil && RelayAddress.pair(in: defaults) == .init(), "nothing to sort")
        for (address, isAway) in [
            ("relay.example", true), ("relay.example.ts.net:8460", true), ("100.101.102.103:8460", true), ("192.0.2.7", true), ("[2001:db8::7]:8460", true), ("[fd7a:115c:a1e0::7]", true),
            ("192.168.1.20:8460", false), ("10.0.0.4", false), ("172.16.0.4", false), ("172.31.0.4", false), ("172.32.0.4", true), ("relay.local", false), ("[fd00::7]", false),
            // Could be either.
            ("desk", false), ("relay.lan:8460", false), ("169.254.1.1", false),
        ] {
            let before = "https://\(address)"
            defaults.removeObject(forKey: RelayAddress.homeKey)
            defaults.set(before, forKey: RelayAddress.key)
            RelayAddress.sort(in: defaults)
            let pair = RelayAddress.pair(in: defaults), url = URL(string: before)
            try expect(pair == (isAway ? .init(away: url) : .init(home: url)), "\(address): \(pair)")
            try expect(defaults.string(forKey: RelayAddress.key) == before && RelayAddress.saved(in: defaults) == url, "\(address) was changed")
        }
        // Two of them, and back to one of either: there is always an address where an earlier Lens looks for it.
        for (pair, main) in [(both, away), (.init(home: home), home), (.init(away: away), away)] as [(RelayAddress.Pair, URL)] {
            RelayAddress.save(pair, in: defaults)
            RelayAddress.sort(in: defaults)
            try expect(RelayAddress.pair(in: defaults) == pair && RelayAddress.saved(in: defaults) == main, "\(pair)")
        }
        RelayAddress.save(.init(home: away, away: away), in: defaults)
        try expect(RelayAddress.pair(in: defaults) == .init(home: away), "the same twice is one")
    }
}
