import Foundation

/// How fast the Bluetooth link to the glasses carries bytes, each way, and what it is running at.
///
/// Down: the glasses are asked for a run of bytes both sides know, which they send as fast as
/// the radio takes them; after a few seconds they are told to stop and what arrived is counted.
/// Up: this phone sends the same bytes for a few seconds and the glasses say how many they got.
/// Nothing is kept on either side. Orange from before the test existed does not answer.
enum GlassesLinkSpeed {
    /// The diagnostics kind of every message of the test.
    static let kind = 40
    /// The most the glasses are asked to send, and the most this phone sends.
    static let mostDown = 2 * 1024 * 1024
    static let mostUp = 1024 * 1024
    /// The bytes in one piece going up: with its wrapping it is one write to the glasses.
    static let upPiece = 200

    /// Byte `at` of the run both sides know.
    static func pattern(_ at: Int) -> UInt8 {
        UInt8(truncatingIfNeeded: at) ^ (UInt8(truncatingIfNeeded: at >> 8) &* 7)
    }

    /// What the connection is running at, as the glasses' Bluetooth controller reported it.
    struct Facts: Sendable, Equatable {
        var mtu = 0
        /// Units of 1.25 ms; 0 when the glasses do not know.
        var interval = 0
        var latency = 0
        /// Units of 10 ms.
        var timeout = 0
        var txOctets = 0
        var txTime = 0
        var rxOctets = 0
        var rxTime = 0
        /// 1 = 1M, 2 = 2M, 3 = coded, 0 = not said.
        var txPhy = 0
        var rxPhy = 0
        var credits = 0

        init() {}

        /// From any answer of the test, or the glasses' link report. `nil` if it carries none.
        init?(_ json: [String: RNLink.JSONValue]) {
            guard let mtu = json["mtu"]?.int, json["txo"] != nil else { return nil }
            self.mtu = mtu
            interval = json["int"]?.int ?? 0
            latency = json["lat"]?.int ?? 0
            timeout = json["to"]?.int ?? 0
            txOctets = json["txo"]?.int ?? 0
            txTime = json["txt"]?.int ?? 0
            rxOctets = json["rxo"]?.int ?? 0
            rxTime = json["rxt"]?.int ?? 0
            txPhy = json["phy"]?.int ?? 0
            rxPhy = json["rphy"]?.int ?? 0
            credits = json["pkts"]?.int ?? 0
        }

        var intervalMs: Double { Double(interval) * 1.25 }

        private static func phy(_ value: Int) -> String {
            switch value {
            case 1: "1M"
            case 2: "2M"
            case 3: "coded"
            default: "?"
            }
        }

        /// The same words the glasses write in their own log.
        var line: String {
            "mtu=\(mtu) interval=\(String(format: "%.2f", intervalMs))ms latency=\(latency) timeout=\(timeout * 10)ms "
                + "tx_octets=\(txOctets) tx_time=\(txTime)us rx_octets=\(rxOctets) rx_time=\(rxTime)us "
                + "phy=\(Self.phy(txPhy))/\(Self.phy(rxPhy)) credits=\(credits)"
        }

        /// For the screen: the three things that decide the speed.
        var short: String {
            "\(String(format: "%g", intervalMs)) ms interval, \(txOctets)-byte packets, \(Self.phy(txPhy)) radio"
        }
    }

    /// One direction's outcome.
    struct Leg: Sendable, Equatable {
        var bytes = 0
        var seconds = 0.0
        /// Milliseconds by the glasses' own clock, where they measured.
        var glassesMs = 0

        var kilobytesPerSecond: Double { seconds > 0 ? Double(bytes) / 1000 / seconds : 0 }
    }

    struct Result: Sendable, Equatable {
        var down = Leg()
        /// Bytes that arrived out of place or were not what both sides know. Always 0 on a sound link.
        var wrong = 0
        var up = Leg()
        /// Bytes this phone sent up; `up.bytes` is what the glasses counted.
        var upSent = 0
        var facts = Facts()

        static func rate(_ leg: Leg) -> String { String(format: "%.1f KB/s", leg.kilobytesPerSecond) }

        /// One line for the desktop's log.
        var line: String {
            "link speed: glasses to phone \(Self.rate(down)) (\(down.bytes) bytes in \(String(format: "%.2f", down.seconds)) s, \(wrong) wrong), "
                + "phone to glasses \(Self.rate(up)) (\(up.bytes) of \(upSent) bytes in \(String(format: "%.2f", up.seconds)) s, glasses clock \(up.glassesMs) ms); "
                + facts.line
        }
    }

    /// What a diagnostics frame is to a running test: a piece of the run, or its end.
    enum Piece: Sendable {
        case data(offset: Int, bytes: Data)
        case done(RNLink.Envelope)
    }

    /// The piece in a diagnostics payload, if it is one. Answers to questions (`"ok"`) are not.
    static func piece(in payload: Data) -> Piece? {
        guard let envelope = try? RNLink.parseEnvelope(payload), envelope.kind == kind, envelope.json["ok"] == nil else { return nil }
        if envelope.json["done"]?.int == 1 { return .done(envelope) }
        if let offset = envelope.json["o"]?.int { return .data(offset: offset, bytes: envelope.data) }
        return nil
    }

    /// How many bytes of `bytes`, which should start at `offset` of the run, are not what they should be.
    static func wrong(_ bytes: Data, at offset: Int) -> Int {
        var count = 0
        for (index, byte) in bytes.enumerated() where byte != pattern(offset + index) { count += 1 }
        return count
    }

    /// `count` bytes of the run from `offset`.
    static func run(from offset: Int, count: Int) -> Data {
        Data((offset..<(offset + count)).map(pattern))
    }

    /// Runs the test both ways. `seconds` is how long each way is given.
    static func measure(
        _ session: GlassesSession, seconds: Double = 6,
        stage: @escaping @Sendable (String) -> Void = { _ in }
    ) async throws -> Result {
        var result = Result()
        stage("Glasses to phone")
        let down: GlassesSession.SpeedDown
        do {
            down = try await session.linkSpeedDown(bytes: mostDown, seconds: seconds)
        } catch let failure as RNLink.Failure where failure.message == "The glasses did not answer." {
            throw RNLink.Failure("The glasses did not answer. Update Orange first: this build cannot test its link.")
        }
        result.down = Leg(bytes: down.bytes, seconds: down.seconds, glassesMs: down.glassesMs)
        result.wrong = down.wrong
        if let facts = down.facts { result.facts = facts }
        stage("Phone to glasses")
        let up = try await session.linkSpeedUp(bytes: mostUp, seconds: seconds)
        result.up = Leg(bytes: up.got, seconds: up.seconds, glassesMs: up.glassesMs)
        result.upSent = up.sent
        if let facts = up.facts { result.facts = facts }
        return result
    }
}
