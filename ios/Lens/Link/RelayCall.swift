import Foundation

enum RelayError: LocalizedError, Sendable {
    /// There is no relay address yet.
    case badURL
    case unreachable
    case server(Int, String)
    case decoding

    var errorDescription: String? {
        switch self {
        case .badURL: RelayAddress.missing
        case .unreachable: "Can't reach your relay. Check that it is running and that this phone can reach it (Tailscale on, if you use it)."
        case .server(403, _): "The relay refused this phone. With Tailscale it answers only the account that owns it."
        case .server(502, let message), .server(503, let message), .server(504, let message):
            message.isEmpty ? "Your computer was reached, but the relay on it is not answering." : message
        case .server(_, let message): message.isEmpty ? "The relay returned an error." : message
        case .decoding: "The relay sent a reply this app does not understand."
        }
    }

    /// Worth trying the same upload again later.
    var isTemporary: Bool {
        switch self {
        case .unreachable, .server(502, _), .server(503, _), .server(504, _), .server(429, _): true
        default: false
        }
    }
}

/// One request to the relay, and what a screen says when it fails.
enum RelayCall {
    /// A request that was called off (the page was left, or pulled to refresh again) is not a relay that
    /// cannot be reached: saying so put a false "Can't reach" on a screen that was connected.
    ///
    /// With two addresses it goes to the one in use, and once to the other when nobody is there (`RelayRoute`).
    static func data(for request: URLRequest, body: Data? = nil, in session: URLSession, by route: RelayRoute = .shared) async throws -> (Data, URLResponse) {
        guard route.place(of: request.url) != nil else {
            do { return try await once(request, body, session) } catch { throw calledOff(error) ? CancellationError() : RelayError.unreachable }
        }
        let place = await route.current(), start = route.time
        do {
            return try await tried(request, body, session, route, place)
        } catch {
            if calledOff(error) { throw CancellationError() }
            guard let other = await route.instead(of: place, slow: (error as? URLError)?.code == .timedOut) else {
                route.nobody(since: start)
                throw RelayError.unreachable
            }
            try Task.checkCancellation()
            // It may have arrived, and doing it twice would be wrong: whoever asked decides, and the next one goes to the other address.
            guard maySendAgain(request) || neverLeft(error) else { throw RelayError.unreachable }
            do {
                return try await tried(request, body, session, route, other)
            } catch {
                if calledOff(error) { throw CancellationError() }
                route.nobody(since: start)
                throw RelayError.unreachable
            }
        }
    }

    private static func once(_ request: URLRequest, _ body: Data?, _ session: URLSession) async throws -> (Data, URLResponse) {
        if let body { return try await session.upload(for: request, from: body) }
        return try await session.data(for: request)
    }

    /// The home address was left while the request waited there.
    private struct Left: Error {}

    private static func tried(_ request: URLRequest, _ body: Data?, _ session: URLSession, _ route: RelayRoute, _ place: RelayRoute.Place) async throws -> (Data, URLResponse) {
        let request = route.moved(request, to: place)
        let work = Task { try await once(request, body, session) }
        let watched = maySendAgain(request) ? route.watch(place) { work.cancel() } : nil
        do {
            let made = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
            _ = route.done(watched)
            // A computer that answers for a relay which is not running is no relay.
            if let code = (made.1 as? HTTPURLResponse)?.statusCode, ![401, 403, 502, 503, 504].contains(code) { route.answered(at: place) }
            return made
        } catch {
            if route.done(watched), !Task.isCancelled { throw Left() }
            throw error
        }
    }

    /// Whether the relay may be given it twice. It knows a piece of sound by its name (`clip`) when that goes to a meeting, and
    /// these others change nothing, or the same thing again. Not a question or a prompt to an agent, which would be done twice.
    static func maySendAgain(_ request: URLRequest) -> Bool {
        guard request.httpMethod ?? "GET" == "POST" else { return true }
        guard let url = request.url, let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return false }
        if parts.path.hasPrefix("/api/meetings/"), parts.path.hasSuffix("/audio") { return parts.queryItems?.contains { $0.name == "clip" && $0.value?.isEmpty == false } == true }
        return ["/api/marks", "/api/todos/done", "/api/prep", "/api/transcribe", "/api/translate", "/api/glasses/release"].contains(parts.path)
    }

    /// There was no connection to send it over.
    private static func neverLeft(_ error: any Error) -> Bool {
        switch (error as? URLError)?.code {
        case .notConnectedToInternet, .dataNotAllowed, .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost, .secureConnectionFailed, .serverCertificateUntrusted,
             .serverCertificateHasBadDate, .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot, .appTransportSecurityRequiresSecureConnection: true
        default: false
        }
    }

    /// The relay answered, and will answer the same however often it is asked: there is no use in
    /// keeping what was sent. Not when it turned the phone away: that can be put right.
    static func hopeless(_ error: any Error) -> Bool {
        guard !calledOff(error), let error = error as? RelayError else { return false }
        return switch error {
        case .badURL, .unreachable, .server(401, _), .server(403, _): false
        case .server, .decoding: !error.isTemporary
        }
    }

    static func calledOff(_ error: any Error) -> Bool {
        Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled
    }

    /// The words for a failure, or nil when the request was only called off: that is nothing to show.
    static func problem(_ error: any Error) -> String? {
        calledOff(error) ? nil : error.localizedDescription
    }

    /// For something the wearer asked for and has to hear about either way.
    static func words(_ error: any Error) -> String {
        problem(error) ?? "It was stopped before it was finished. Try again."
    }
}
