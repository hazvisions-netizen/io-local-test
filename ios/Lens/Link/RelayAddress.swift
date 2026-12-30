import Foundation

/// The address of the owner's own relay, or two of them. Lens comes without one: it is typed on
/// the first opening or in Settings, and kept only on this phone.
enum RelayAddress {
    /// The one address there is, at home or away. With two it is the one for away. So whether there is a relay at all
    /// is told by this alone, and an earlier Lens finds an address that works.
    static let key = "relayAddress"
    /// The one at home: the same as `key` when it is the only one, and "" when there is none.
    static let homeKey = "relayHomeAddress"
    /// The first opening's question has been answered or put off, and is not asked again.
    static let askedKey = "relayAddressAsked"

    /// Shown wherever something needs the relay and there is no address yet.
    static var missing: String { BrainMode.isPhone ? BrainMode.needsRelay : "Set the relay address in Settings." }
    static let unusable = "That is not an address Lens can use. It looks like computer.example.ts.net or computer.example.ts.net:8460."

    /// What was typed as the address the relay is called at, or nil when it is not one. Takes a
    /// host, a host with a port, or a whole https address, of which only host and port are kept.
    static func normal(_ typed: String) -> URL? {
        var rest = Substring(typed.trimmingCharacters(in: .whitespacesAndNewlines))
        if let mark = rest.range(of: "://") {
            guard rest[..<mark.lowerBound].lowercased() == "https" else { return nil }
            rest = rest[mark.upperBound...]
        }
        rest = rest.prefix { !"/?#".contains($0) }
        let pattern = /([a-z0-9](?:[a-z0-9._\-]*[a-z0-9])?|\[[0-9a-f:.]+\])(?::([0-9]{1,5}))?/
        guard let parts = rest.lowercased().wholeMatch(of: pattern), !parts.1.contains("..") else { return nil }
        var port = ""
        if let given = parts.2 {
            guard let number = Int(given), (1...65535).contains(number) else { return nil }
            port = ":\(number)"
        }
        return URL(string: "https://\(parts.1)\(port)")
    }

    static func saved(in defaults: UserDefaults = .standard) -> URL? {
        defaults.string(forKey: key).flatMap(normal)
    }

    /// Whether to ask for the address as Lens opens: there is none, and it was not put off before.
    static func shouldAsk(in defaults: UserDefaults = .standard) -> Bool {
        saved(in: defaults) == nil && !defaults.bool(forKey: askedKey)
    }

    // MARK: Two addresses

    struct Pair: Sendable, Equatable {
        var home: URL?
        var away: URL?
        /// The one that `key` holds.
        var main: URL? { away ?? home }
    }

    static func pair(in defaults: UserDefaults = .standard) -> Pair {
        guard let main = saved(in: defaults) else { return Pair() }
        // Not sorted yet: as an earlier Lens left it.
        guard let kept = defaults.string(forKey: homeKey) else { return isAway(main) ? Pair(away: main) : Pair(home: main) }
        let home = normal(kept)
        return home == main ? Pair(home: main) : Pair(home: home, away: main)
    }

    static func save(_ pair: Pair, in defaults: UserDefaults = .standard) {
        defaults.set(pair.home?.absoluteString ?? "", forKey: homeKey)
        defaults.set(pair.main?.absoluteString ?? "", forKey: key)
    }

    /// Puts the one address of an earlier Lens into the field it belongs to. The address itself is not touched.
    static func sort(in defaults: UserDefaults = .standard) {
        guard defaults.string(forKey: homeKey) == nil, saved(in: defaults) != nil else { return }
        save(pair(in: defaults), in: defaults)
    }

    /// Whether an address is plainly one that is reached from anywhere: a Tailscale one, or a public one. A name that could
    /// be either, like "desk", is not.
    static func isAway(_ url: URL) -> Bool {
        let host = (url.host() ?? "").lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if host.contains(":") {
            // Tailscale has its own range among the private ones.
            return host.hasPrefix("fd7a:115c:a1e0:") || host.wholeMatch(of: /(f[cd][0-9a-f]{2}|fe[89ab][0-9a-f]):.*|::1?/) == nil
        }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        if parts.allSatisfy({ Int($0) != nil }) {
            let four = parts.compactMap { Int($0) }
            guard four.count == 4, four.allSatisfy({ 0...255 ~= $0 }) else { return false }
            return switch (four[0], four[1]) {
            case (0, _), (10, _), (127, _), (169, 254), (172, 16...31), (192, 168): false
            default: true
            }
        }
        return parts.count > 1 && !["local", "localhost", "lan", "home", "internal", "arpa"].contains(parts.last ?? "")
    }

    // MARK: Is a relay there?

    struct Answer: Sendable, Equatable {
        let reached: Bool
        let words: String
    }

    struct Health: Decodable, Sendable {
        let ok: Bool
        let whisper: Bool
        var model: String?
        /// What the assistant is called, given only when it is not Claude that answers.
        var assistant: String?
    }

    /// What the relay says of itself, or nil when none answers.
    static func health(_ base: URL, within time: TimeInterval = 10) async -> Health? {
        var request = URLRequest(url: base.appending(path: "api/health"))
        request.timeoutInterval = time
        request.cachePolicy = .reloadIgnoringLocalCacheData
        // The whole of it is to be over by then, not only each wait in it.
        let setup = URLSessionConfiguration.ephemeral
        setup.timeoutIntervalForResource = time
        let session = URLSession(configuration: setup)
        defer { session.finishTasksAndInvalidate() }
        guard let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONDecoder().decode(Health.self, from: data)
    }

    /// Calls the relay's health route and says in plain words how that went.
    static func check(_ base: URL) async -> Answer {
        var request = URLRequest(url: base.appending(path: "api/health"))
        request.timeoutInterval = 10
        request.cachePolicy = .reloadIgnoringLocalCacheData
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200 else { return Answer(reached: false, words: why(status: code)) }
            guard let health = try? JSONDecoder().decode(Health.self, from: data), health.ok else {
                return Answer(reached: false, words: "Not reached: something answers at this address, but it is not a relay. Check the port.")
            }
            return Answer(reached: true, words: health.whisper ? "Reached. The relay answers and speech-to-text is running."
                                                               : "Reached. The relay answers, but speech-to-text on that computer is off.")
        } catch {
            return Answer(reached: false, words: why((error as? URLError)?.code ?? .unknown))
        }
    }

    static func why(status: Int) -> String {
        switch status {
        case 401, 403: "Not reached: the relay refused this phone. With Tailscale it answers only the account that owns it."
        case 502, 503, 504: "Not reached: the computer answers, but the relay on it is not running."
        default: "Not reached: something answers at this address, but it is not a relay. Check the port."
        }
    }

    static func why(_ code: URLError.Code) -> String {
        switch code {
        case .notConnectedToInternet, .dataNotAllowed, .networkConnectionLost:
            "Not reached: this phone has no network connection."
        case .cannotFindHost, .dnsLookupFailed:
            "Not reached: no computer has this name. Check the spelling, and that Tailscale is on, if you use it."
        case .cannotConnectToHost:
            "Not reached: nothing answers there. Check the port, and that the relay is running."
        case .timedOut:
            "Not reached: no answer in 10 seconds. Check that the computer is awake, and that Tailscale is on, if you use it."
        case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateNotYetValid,
             .serverCertificateHasUnknownRoot, .appTransportSecurityRequiresSecureConnection:
            "Not reached: there is no secure connection at this address. With Tailscale, use the computer's full name, not its number. An address on your own network needs a certificate that this iPhone trusts."
        default:
            "Not reached. Check the address, that the computer is awake, and that Tailscale is on, if you use it."
        }
    }
}
