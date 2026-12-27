import Foundation

/// Whatever carries bytes to and from the glasses: Bluetooth on the phone, a pipe in tests.
protocol LinkTransport: Sendable {
    /// The pairing descriptor. Its first six bytes are the glasses' address.
    func pairingInfo() async throws -> Data
    /// Send these bytes, split however the link needs.
    func send(_ data: Data) async throws
    /// Bytes from the glasses as they arrive. Ends when the link drops.
    func notifications() -> AsyncStream<Data>
}

/// One signed-in conversation with the glasses. Requests go one at a time; each is sent once.
actor GlassesSession {
    struct Status: Sendable, Equatable {
        var firmware: String?
        var battery: Int?
    }

    private let transport: any LinkTransport
    private let phone: Data
    private let random: @Sendable () -> Data
    private let timeout: Duration
    private var reader = RNLink.FrameReader()
    private var sequence: UInt16 = 2
    private var failure: RNLink.Failure?
    private var waiting: (id: Int, match: @Sendable (RNLink.Frame) -> Bool, done: CheckedContinuation<RNLink.Frame, any Error>)?
    private var waitID = 0
    /// Several storage answers being collected for one batch of questions (see `storage`).
    private var gathering: (id: Int, want: Int, got: [GlassesBackup.Answer], done: CheckedContinuation<[GlassesBackup.Answer], any Error>)?
    /// The glasses said, unasked, that there is sound waiting to be read (see `GlassesAudio`).
    private var nudged = false
    /// Pieces of blocks the glasses sent unasked (business 0xF4), in the order they came.
    private var pushed: [Data] = []
    /// A link speed test's pieces being counted as they arrive (see `linkSpeedDown`).
    private var speed: SpeedCount?
    /// How many storage questions these glasses take at once, once asked (see `storageWindow`).
    private var storageWindowKnown: Int?
    private var busy = false
    private var queue: [CheckedContinuation<Void, Never>] = []
    private var pump: Task<Void, Never>?
    private let actionSink: AsyncStream<GlassesWire.Action>.Continuation
    private let updateSink: AsyncStream<RNLink.Envelope>.Continuation

    /// What stock firmware asks for and reports during a firmware update. Ends when the link drops.
    nonisolated let updateMessages: AsyncStream<RNLink.Envelope>

    /// What the wearer does on the glasses, in order. Ends when the link drops.
    nonisolated let actions: AsyncStream<GlassesWire.Action>

    /// `phone` is six bytes that name this phone to the glasses.
    init(
        transport: any LinkTransport,
        phone: Data,
        timeout: Duration = .seconds(12),
        random: @escaping @Sendable () -> Data = { Data((0..<4).map { _ in UInt8.random(in: 0...255) }) }
    ) {
        self.transport = transport
        self.phone = phone
        self.timeout = timeout
        self.random = random
        (actions, actionSink) = AsyncStream.makeStream(of: GlassesWire.Action.self)
        (updateMessages, updateSink) = AsyncStream.makeStream(of: RNLink.Envelope.self)
    }

    // MARK: Receiving

    private func startPump() {
        guard pump == nil else { return }
        let stream = transport.notifications()
        pump = Task { [weak self] in
            for await chunk in stream {
                await self?.receive(chunk)
            }
            await self?.fail(RNLink.Failure("The glasses disconnected."))
        }
    }

    private func receive(_ chunk: Data) {
        guard failure == nil else { return }
        let frames: [RNLink.Frame]
        do {
            frames = try reader.feed(chunk)
        } catch {
            return fail(error as? RNLink.Failure ?? RNLink.Failure("The glasses sent something unreadable."))
        }
        for frame in frames {
            if frame.business == GlassesAudio.pushBusiness {
                // A piece of what the glasses heard, sent without being asked for.
                pushed.append(frame.payload)
            } else if speed != nil, frame.business == RNLink.Business.diagnostics.rawValue,
               let piece = GlassesLinkSpeed.piece(in: frame.payload) {
                count(piece)
            } else if var gathering, frame.business == RNLink.Business.diagnostics.rawValue,
               let answer = GlassesBackup.answer(in: frame.payload) {
                gathering.got.append(answer)
                if gathering.got.count >= gathering.want {
                    self.gathering = nil
                    gathering.done.resume(returning: gathering.got)
                } else {
                    self.gathering = gathering
                }
            } else if let waiting, waiting.match(frame) {
                self.waiting = nil
                waiting.done.resume(returning: frame)
            } else if frame.business == RNLink.Business.diagnostics.rawValue,
                      (try? RNLink.parseEnvelope(frame.payload))?.kind == 34 {
                // Not an answer to anything: no request waits for this kind, so none takes it for its own.
                nudged = true
            } else if frame.business == RNLink.Business.appUpdate.rawValue,
                      let envelope = try? RNLink.parseEnvelope(frame.payload),
                      let action = GlassesWire.action(from: envelope) {
                actionSink.yield(action)
            } else if frame.business == RNLink.Business.ota.rawValue,
                      let envelope = try? RNLink.parseEnvelope(frame.payload) {
                updateSink.yield(envelope)
            }
            // Anything else (status pushes, echoes nobody asked for) is not needed and is dropped.
        }
    }

    private func fail(_ error: RNLink.Failure) {
        guard failure == nil else { return }
        failure = error
        if let waiting {
            self.waiting = nil
            waiting.done.resume(throwing: error)
        }
        if let gathering {
            self.gathering = nil
            gathering.done.resume(throwing: error)
        }
        if let done = speed?.done {
            speed?.done = nil
            done.resume()
        }
        actionSink.finish()
        updateSink.finish()
    }

    private func timedOut(_ id: Int) {
        guard let waiting, waiting.id == id else { return }
        self.waiting = nil
        waiting.done.resume(throwing: RNLink.Failure("The glasses did not answer."))
    }

    /// Time is up for a batch of storage questions: what did arrive is handed back.
    private func gatherTimedOut(_ id: Int) {
        guard let gathering, gathering.id == id else { return }
        self.gathering = nil
        gathering.done.resume(returning: gathering.got)
    }

    func close() {
        pump?.cancel()
        fail(RNLink.Failure("The link was closed."))
    }

    // MARK: Sending

    private func lock() async {
        if busy {
            await withCheckedContinuation { queue.append($0) }
        } else {
            busy = true
        }
    }

    private func unlock() {
        if queue.isEmpty { busy = false } else { queue.removeFirst().resume() }
    }

    private func write(_ sequence: UInt16, _ business: RNLink.Business, _ payload: Data) async throws {
        if let failure { throw failure }
        try await transport.send(RNLink.frame(sequence: sequence, business: business, payload: payload))
    }

    private func nextSequence() -> UInt16 {
        defer { sequence &+= 1 }
        return sequence
    }

    /// Send one frame and wait for the first frame back that `match` accepts.
    private func request(
        _ business: RNLink.Business, _ payload: Data, sequence fixed: UInt16? = nil,
        match: @escaping @Sendable (RNLink.Frame) -> Bool
    ) async throws -> RNLink.Frame {
        await lock()
        defer { unlock() }
        if let failure { throw failure }
        waitID += 1
        let id = waitID
        let timeout = timeout
        let timer = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            if !Task.isCancelled { await self?.timedOut(id) }
        }
        defer { timer.cancel() }
        let frame = RNLink.frame(sequence: fixed ?? nextSequence(), business: business, payload: payload)
        return try await withCheckedThrowingContinuation { done in
            // Listen before sending, so a fast answer is not missed.
            waiting = (id, match, done)
            Task {
                do {
                    try await self.transport.send(frame)
                } catch {
                    self.fail(RNLink.Failure("Could not send to the glasses."))
                }
            }
        }
    }

    /// Send a frame the glasses do not answer.
    private func post(_ business: RNLink.Business, _ payload: Data) async throws {
        await lock()
        defer { unlock() }
        try await write(nextSequence(), business, payload)
    }

    // MARK: Sign-in

    /// Prove to the glasses that this is a companion app, and check they are the glasses they say.
    func signIn(name: String = "Lens") async throws {
        startPump()
        let descriptor = try await transport.pairingInfo()
        guard descriptor.count == 20 else { throw RNLink.Failure("These do not look like the glasses.") }
        let glasses = Data(descriptor.prefix(6))
        let pairing = RNLink.Business.pairing.rawValue

        let first = try await request(.pairing, RNLink.hello(phone: phone, name: name), sequence: 0) {
            $0.business == pairing && $0.payload.first == 17
        }
        let hello = try RNLink.container(first.payload, tag: 17)
        guard hello[17] == glasses, let version = hello[16], version == Data([1]) || version == Data([2]) else {
            throw RNLink.Failure("The glasses answered as a different device.")
        }
        guard (hello[26] ?? Data()).isEmpty, hello[25] == nil else {
            throw RNLink.Failure("These glasses are tied to an account. Lens only signs in as a guest.")
        }
        let mine = random()
        let challenge = RNLink.tlv(24, RNLink.tlv(16, mine) + RNLink.tlv(17, RNLink.proof(random: mine, phone: phone, glasses: glasses)))
        let second = try await request(.pairing, challenge, sequence: 1) {
            $0.business == pairing && $0.payload.first == 25
        }
        let answer = try RNLink.container(second.payload, tag: 25)
        guard let theirs = answer[16], answer[17] == RNLink.proof(random: theirs, phone: phone, glasses: glasses) else {
            throw RNLink.Failure("The glasses failed the sign-in check.")
        }
    }

    // MARK: Dashboard

    private func app(kind: Int, json: String, data: Data = Data()) async throws -> RNLink.Envelope {
        let business = RNLink.Business.appUpdate.rawValue
        let frame = try await request(.appUpdate, RNLink.envelope(kind: kind, json: json, data: data)) { frame in
            frame.business == business && (try? RNLink.parseEnvelope(frame.payload))?.kind == kind
        }
        return try RNLink.parseEnvelope(frame.payload)
    }

    private func put(json: String, value: String, what: String) async throws {
        let data = Data(value.utf8)
        guard data.count <= GlassesWire.maxValueBytes else { throw RNLink.Failure("\(what) is too long for the glasses.") }
        let reply = try await app(kind: 5, json: json, data: data)
        guard reply.json["result"]?.bool == true else { throw RNLink.Failure("The glasses refused \(what). Their firmware may be older than this app.") }
    }

    /// Set one text field of the dashboard.
    func put(_ field: GlassesWire.Field, _ value: String) async throws {
        try await put(json: "{\"field\":\"\(field.rawValue)\"}", value: value, what: field.rawValue)
    }

    /// Set row `index` of a list that has `count` rows at revision `rev`. `count` 0 empties the list.
    func put(row name: String, index: Int, count: Int, rev: Int, _ value: String) async throws {
        try await put(json: "{\"field\":\"\(name)\",\"index\":\(index),\"count\":\(count),\"rev\":\(rev)}", value: value, what: name)
    }

    // MARK: Clock, phone and settings

    func setClock(_ date: Date, calendar: Calendar = .current) async throws {
        let parts = calendar.dateComponents([.year, .month, .day, .weekday, .hour, .minute, .second], from: date)
        let year = UInt16(clamping: parts.year ?? 2000)
        // The glasses count Monday as 1 and Sunday as 7.
        let weekday = UInt8(((parts.weekday ?? 2) + 5) % 7 + 1)
        try await post(.system, Data([
            1, 0x01, UInt8(year & 0xFF), UInt8(year >> 8), UInt8(parts.month ?? 1), UInt8(parts.day ?? 1), weekday,
            UInt8(parts.hour ?? 0), UInt8(parts.minute ?? 0), UInt8(parts.second ?? 0),
        ]))
    }

    /// Tells the glasses the phone is here. They show "phone not connected" until they hear this.
    func setPhoneState(battery: Int, charging: Bool) async throws {
        try await post(.system, Data([1, 0x02, UInt8(clamping: max(0, battery)), charging ? 1 : 0, 1, 0]))
    }

    private static func isSettings(_ frame: RNLink.Frame) -> Bool {
        frame.business == RNLink.Business.system.rawValue && (12...13).contains(frame.payload.count) && frame.payload.prefix(2) == Data([1, 0x03])
    }

    /// The glasses' settings as they store them: twelve bytes, or thirteen when the firmware also
    /// has a screen height. Lens changes only its own.
    func readSettings() async throws -> Data {
        try await request(.system, Data([1, 0x06]), match: Self.isSettings).payload
    }

    /// Write settings and return what the glasses report back.
    func writeSettings(_ settings: Data) async throws -> Data {
        guard (12...13).contains(settings.count), settings.prefix(2) == Data([1, 0x03]) else { throw RNLink.Failure("Those are not glasses settings.") }
        return try await request(.system, settings, match: Self.isSettings).payload
    }

    /// Ask the firmware-update service something and wait for its answer of the same kind.
    func update(kind: Int, json: String = "{}") async throws -> RNLink.Envelope {
        let business = RNLink.Business.ota.rawValue
        var payload = RNLink.envelope(kind: kind, json: json)
        payload.append(contentsOf: [0x22, 0x00])
        let frame = try await request(.ota, payload) { frame in
            frame.business == business && (try? RNLink.parseEnvelope(frame.payload))?.kind == kind
        }
        return try RNLink.parseEnvelope(frame.payload)
    }

    /// Answer something the glasses asked for during a firmware update.
    func answerUpdate(kind: Int, json: Data, data: Data = Data()) async throws {
        var payload = Data([0x08, 0x01, 0x10]) + RNLink.varint(kind)
        payload.append(0x1A)
        payload.append(RNLink.varint(json.count))
        payload.append(json)
        if !data.isEmpty || kind == 7 {
            payload.append(0x22)
            payload.append(RNLink.varint(data.count))
            payload.append(data)
        }
        try await post(.ota, payload)
    }

    /// The newest part of the glasses' own log, oldest line first.
    ///
    /// The glasses keep the last 16 KiB and number every byte they ever wrote. A request names
    /// the byte to start at; one from before what is kept is answered from the oldest byte kept,
    /// without saying so. So the end is found first (the first byte number that gets nothing
    /// back), and reading starts a little less than 16 KiB before it.
    func log() async throws -> Data {
        let business = RNLink.Business.diagnostics.rawValue
        func part(_ from: Int) async throws -> RNLink.Envelope {
            let frame = try await request(.diagnostics, RNLink.envelope(kind: 4, json: "{\"from\":\(from)}")) { frame in
                frame.business == business && (try? RNLink.parseEnvelope(frame.payload))?.kind == 4
            }
            return try RNLink.parseEnvelope(frame.payload)
        }
        var written = 0  // a byte number that has been written
        var end = 1      // becomes the first that has not
        while end < 1 << 31, try await !part(end).data.isEmpty {
            written = end
            end *= 2
        }
        while end - written > 1 {
            let middle = (written + end) / 2
            if try await part(middle).data.isEmpty { end = middle } else { written = middle }
        }
        var log = Data()
        let start = max(0, end - 15000)
        for _ in 0..<200 {
            let next = try await part(start + log.count)
            log.append(next.data)
            if next.data.isEmpty || next.json["more"]?.int != 1 { break }
        }
        return log
    }

    /// How listening through the glasses' microphone is going (`GlassesAudio.Status`). With
    /// `on` the glasses are also told to capture, or to stop; with `codec`, what to encode with
    /// (1 ADPCM, 2 Opus; a firmware that has only ADPCM takes no notice), and with `kbps`,
    /// Opus's rate (12 to 32).
    /// `push` asks for blocks to be sent as they are made, with no asking for each; `have` says
    /// which blocks of which start of the glasses the phone has safely (all below the number).
    func audioStatus(
        on: Bool? = nil, codec: UInt8? = nil, kbps: Int? = nil, push: Bool? = nil, have: (boot: UInt32, below: UInt32)? = nil,
        power: (slowClock: Bool, radioSleep: Bool)? = nil,
        folded: (deeper: Bool, deepMinutes: Int, depth: Int, shipTest: Bool)? = nil,
        memoryTrial: Bool? = nil
    ) async throws -> RNLink.Envelope {
        let business = RNLink.Business.diagnostics.rawValue
        let fields = [
            on.map { "\"on\":\($0 ? 1 : 0)" }, codec.map { "\"codec\":\($0)" }, kbps.map { "\"kbps\":\($0)" },
            push.map { "\"push\":\($0 ? 1 : 0)" }, have.map { "\"boot\":\($0.boot),\"ack\":\($0.below)" },
            // The two battery trials in Maintenance. A firmware without them reads past the words.
            power.map { "\"slow\":\($0.slowClock ? 1 : 0),\"rsl\":\($0.radioSleep ? 1 : 0)" },
            // The trials for folded glasses: a deeper rest, deep sleep after so many minutes
            // (0 is off) at a depth, and, once, a test of ship mode.
            folded.map { "\"dfr\":\($0.deeper ? 1 : 0),\"dsl\":\($0.deepMinutes),\"dsd\":\($0.depth)" + ($0.shipTest ? ",\"ship\":1" : "") },
            // The trial of the glasses' extra memory in Maintenance.
            memoryTrial.map { "\"xmem\":\($0 ? 1 : 0)" },
        ].compactMap { $0 }
        let json = "{" + fields.joined(separator: ",") + "}"
        let frame = try await request(.diagnostics, RNLink.envelope(kind: 32, json: json)) { frame in
            frame.business == business && (try? RNLink.parseEnvelope(frame.payload))?.kind == 32
        }
        return try RNLink.parseEnvelope(frame.payload)
    }

    /// A piece of block `seq` of what the glasses heard, from byte `off`; blocks below `ack` are
    /// safely on the phone and may go. The answer says which block and byte it is really for.
    func audioRead(boot: UInt32, ack: UInt32, seq: UInt32, off: Int) async throws -> RNLink.Envelope {
        let business = RNLink.Business.diagnostics.rawValue
        let json = "{\"boot\":\(boot),\"ack\":\(ack),\"seq\":\(seq),\"off\":\(off)}"
        let frame = try await request(.diagnostics, RNLink.envelope(kind: 33, json: json)) { frame in
            frame.business == business && (try? RNLink.parseEnvelope(frame.payload))?.kind == 33
        }
        return try RNLink.parseEnvelope(frame.payload)
    }

    /// Whether the glasses have said there is sound waiting since this was last asked.
    /// The pieces the glasses have sent unasked since this was last called.
    func audioPushed() -> [Data] {
        defer { pushed.removeAll(keepingCapacity: true) }
        return pushed
    }

    func audioNudged() -> Bool {
        defer { nudged = false }
        return nudged
    }

    /// Ask the glasses to record a microphone test now (see `GlassesMicTest`). Firmware from
    /// before it could be asked does not answer.
    func micTestStart(pair: Int? = nil) async throws -> RNLink.Envelope {
        let business = RNLink.Business.diagnostics.rawValue
        // With a pair the glasses record two of their pickups at once; without, the one as before.
        let json = pair.map { "{\"go\":1,\"pair\":\($0)}" } ?? "{\"go\":1}"
        let frame = try await request(.diagnostics, RNLink.envelope(kind: 31, json: json)) { frame in
            frame.business == business && (try? RNLink.parseEnvelope(frame.payload))?.kind == 31
        }
        return try RNLink.parseEnvelope(frame.payload)
    }

    /// One piece of a microphone test's clip `clip` (0 or 1), from byte `from`. An answer to an
    /// earlier, given-up request for another piece or the other clip is not taken for this one.
    func micClip(from: Int, clip: Int = 0) async throws -> RNLink.Envelope {
        let business = RNLink.Business.diagnostics.rawValue
        let frame = try await request(.diagnostics, RNLink.envelope(kind: 30, json: "{\"from\":\(from),\"clip\":\(clip)}")) { frame in
            guard frame.business == business, let answer = try? RNLink.parseEnvelope(frame.payload), answer.kind == 30 else { return false }
            return answer.json["ok"]?.int != 1 || (answer.json["from"]?.int == from && (answer.json["clip"]?.int ?? 0) == clip)
        }
        return try RNLink.parseEnvelope(frame.payload)
    }

    /// Ask the glasses' storage a few questions at once (a backup: `GlassesBackup`) and collect
    /// the answers. Each answer says what it answers, so their order does not matter. Returns
    /// fewer than were asked if some did not come within `patience`; reading changes nothing on
    /// the glasses, so asking again is always safe.
    func storage(_ asks: [GlassesBackup.Ask], patience: Duration = .seconds(4)) async throws -> [GlassesBackup.Answer] {
        guard !asks.isEmpty else { return [] }
        await lock()
        defer { unlock() }
        if let failure { throw failure }
        waitID += 1
        let id = waitID
        let timer = Task { [weak self] in
            try? await Task.sleep(for: patience)
            if !Task.isCancelled { await self?.gatherTimedOut(id) }
        }
        defer { timer.cancel() }
        let frames = asks.map { RNLink.frame(sequence: nextSequence(), business: .diagnostics, payload: RNLink.envelope(kind: $0.k, json: $0.j)) }
        return try await withCheckedThrowingContinuation { done in
            // Listen before sending, so a fast answer is not missed.
            gathering = (id, asks.count, [], done)
            Task {
                do {
                    for frame in frames { try await self.transport.send(frame) }
                } catch {
                    self.fail(RNLink.Failure("Could not send to the glasses."))
                }
            }
        }
    }

    /// How many storage questions to have in the air at once. Orange that sends its answers
    /// in long packets says so in its link report and takes more; older Orange gets the eight
    /// it always did. Asked once a connection.
    func storageWindow() async -> Int {
        if let storageWindowKnown { return storageWindowKnown }
        let business = RNLink.Business.diagnostics.rawValue
        let report = try? await request(.diagnostics, RNLink.envelope(kind: 1, json: "{}")) { frame in
            frame.business == business && (try? RNLink.parseEnvelope(frame.payload))?.kind == 1
        }
        let said = report.flatMap { try? RNLink.parseEnvelope($0.payload) }?.json["bwin"]?.int
        let window = min(max(said ?? GlassesBackup.window, 1), 24)
        storageWindowKnown = window
        return window
    }

    // MARK: Link speed (see `GlassesLinkSpeed`)

    private struct SpeedCount {
        var bytes = 0
        var wrong = 0
        var first: ContinuousClock.Instant?
        var last: ContinuousClock.Instant?
        var end: RNLink.Envelope?
        var done: CheckedContinuation<Void, Never>?
    }

    struct SpeedDown: Sendable {
        let bytes: Int
        let wrong: Int
        let seconds: Double
        let glassesMs: Int
        let facts: GlassesLinkSpeed.Facts?
    }

    struct SpeedUp: Sendable {
        let sent: Int
        let got: Int
        let seconds: Double
        let glassesMs: Int
        let facts: GlassesLinkSpeed.Facts?
    }

    private func count(_ piece: GlassesLinkSpeed.Piece) {
        guard var speed else { return }
        let now = ContinuousClock.now
        switch piece {
        case .data(let offset, let bytes):
            // A piece out of place is counted whole as wrong: the link keeps order, so it never is.
            speed.wrong += offset == speed.bytes ? GlassesLinkSpeed.wrong(bytes, at: offset) : bytes.count
            speed.bytes += bytes.count
            if speed.first == nil { speed.first = now }
            speed.last = now
            self.speed = speed
        case .done(let envelope):
            speed.end = envelope
            let done = speed.done
            speed.done = nil
            self.speed = speed
            done?.resume()
        }
    }

    private func speedWaitOver() {
        guard let done = speed?.done else { return }
        speed?.done = nil
        done.resume()
    }

    private func speedAsk(_ json: String) async throws -> RNLink.Envelope {
        let business = RNLink.Business.diagnostics.rawValue
        let frame = try await request(.diagnostics, RNLink.envelope(kind: GlassesLinkSpeed.kind, json: json)) { frame in
            guard frame.business == business, let answer = try? RNLink.parseEnvelope(frame.payload) else { return false }
            return answer.kind == GlassesLinkSpeed.kind && answer.json["ok"] != nil
        }
        return try RNLink.parseEnvelope(frame.payload)
    }

    /// Have the glasses send up to `bytes` as fast as they can, for at most `seconds`, and
    /// count what arrives. The time is from the first piece to the last.
    func linkSpeedDown(bytes: Int, seconds: Double) async throws -> SpeedDown {
        guard speed == nil else { throw RNLink.Failure("A link speed test is already running.") }
        speed = SpeedCount()
        defer { speed = nil }
        let begun = try await speedAsk("{\"down\":\(bytes)}")
        guard begun.json["ok"]?.int == 1 else { throw RNLink.Failure("The glasses would not start the test.") }
        var facts = GlassesLinkSpeed.Facts(begun.json)
        if speed?.end == nil, failure == nil {
            let timer = Task { [weak self] in
                try? await Task.sleep(for: .seconds(seconds))
                if !Task.isCancelled { await self?.speedWaitOver() }
            }
            defer { timer.cancel() }
            await withCheckedContinuation { done in speed?.done = done }
        }
        if let failure { throw failure }
        if speed?.end == nil {
            // Time is up: tell the glasses to stop. Their answer comes behind every piece sent.
            let stopped = try await speedAsk("{\"down\":0}")
            facts = GlassesLinkSpeed.Facts(stopped.json) ?? facts
        }
        let counted = speed ?? SpeedCount()
        if let end = counted.end { facts = GlassesLinkSpeed.Facts(end.json) ?? facts }
        let took = counted.first.flatMap { first in counted.last.map { $0 - first } } ?? .zero
        return SpeedDown(
            bytes: counted.bytes, wrong: counted.wrong,
            seconds: Double(took.components.seconds) + Double(took.components.attoseconds) / 1e18,
            glassesMs: counted.end?.json["ms"]?.int ?? 0, facts: facts
        )
    }

    /// Send the glasses up to `bytes` for at most `seconds` and have them say how many arrived.
    /// The time is from the first piece sent to their answer, which comes after the last.
    func linkSpeedUp(bytes: Int, seconds: Double) async throws -> SpeedUp {
        let begun = try await speedAsk("{\"up\":1}")
        guard begun.json["ok"]?.int == 1 else { throw RNLink.Failure("The glasses would not start the test.") }
        let clock = ContinuousClock()
        let start = clock.now
        var sent = 0
        while sent < bytes, clock.now - start < .seconds(seconds) {
            let piece = GlassesLinkSpeed.run(from: sent, count: min(GlassesLinkSpeed.upPiece, bytes - sent))
            try await post(.diagnostics, RNLink.envelope(kind: GlassesLinkSpeed.kind, json: "{\"o\":\(sent)}", data: piece))
            sent += piece.count
        }
        let end = try await speedAsk("{\"end\":1}")
        let took = clock.now - start
        return SpeedUp(
            sent: sent, got: end.json["got"]?.int ?? 0,
            seconds: Double(took.components.seconds) + Double(took.components.attoseconds) / 1e18,
            glassesMs: end.json["ms"]?.int ?? 0, facts: GlassesLinkSpeed.Facts(end.json)
        )
    }

    /// Send a new Orange build to glasses that are running Orange, which check it whole, write
    /// it over their own and restart. Nothing is written unless every byte arrived and its
    /// hashes match; the stock firmware beside it is never touched.
    ///
    /// Pieces go several at a time with one answer for the lot; the answer says which byte the
    /// glasses want next, so a piece lost on the way is simply sent again from there.
    func install(
        _ payload: Data, crc32: UInt32, sha256: String, progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        let business = RNLink.Business.diagnostics.rawValue
        func ask(_ kind: Int, _ json: String, _ data: Data = Data()) async throws -> RNLink.Envelope {
            let frame = try await request(.diagnostics, RNLink.envelope(kind: kind, json: json, data: data)) { frame in
                frame.business == business && (try? RNLink.parseEnvelope(frame.payload))?.kind == kind
            }
            return try RNLink.parseEnvelope(frame.payload)
        }
        let bytes = [UInt8](payload)
        let begun = try await ask(10, "{\"size\":\(bytes.count),\"crc32\":\(crc32),\"sha256\":\"\(sha256)\"}")
        guard begun.json["ok"]?.int == 1 else { throw RNLink.Failure(Self.refusal(begun, size: bytes.count)) }
        let piece = min(max(begun.json["chunk"]?.int ?? 200, 32), 200)
        let window = min(max(begun.json["win"]?.int ?? 8, 1), 16)
        var at = 0
        var unanswered = 0
        var setbacks = 0
        while at < bytes.count {
            let end = min(at + piece, bytes.count)
            let data = Data(bytes[at..<end])
            unanswered += 1
            guard unanswered >= window || end == bytes.count else {
                try await post(.diagnostics, RNLink.envelope(kind: 11, json: "{\"o\":\(at)}", data: data))
                at = end
                continue
            }
            unanswered = 0
            let answer = try await ask(11, "{\"o\":\(at),\"a\":1}", data)
            guard let next = answer.json["next"]?.int, next >= 0, next <= bytes.count else {
                throw RNLink.Failure("The glasses stopped taking the update (\(answer.json["err"]?.string ?? "no reason given")).")
            }
            if next != end {
                setbacks += 1
                guard setbacks < 200 else { throw RNLink.Failure("The update kept getting lost on the way. Bring the phone closer and try again.") }
            }
            at = next
            progress(Double(at) / Double(bytes.count))
        }
        let done = try await ask(12, "{\"commit\":1}")
        guard done.json["ok"]?.int == 1 else { throw RNLink.Failure(Self.refusal(done, size: bytes.count)) }
    }

    /// Why the glasses would not take an update, in words.
    private static func refusal(_ answer: RNLink.Envelope, size: Int) -> String {
        switch answer.json["err"]?.string {
        case "low_battery":
            "The glasses' battery is at \(answer.json["bat"]?.int ?? 0)%. Charge them past 20% first."
        case "bad_size":
            if let most = answer.json["max"]?.int, size > most, most < 600_000 {
                "The firmware on the glasses is from before updates this large could be sent from Lens. Install this one the old way, after a Roll Back; from then on updates happen here."
            } else {
                "The update is not a size the glasses accept."
            }
        case "not_mux": "These glasses were not set up to run Orange beside the stock firmware."
        case "unsupported": "The firmware on the glasses cannot take updates from Lens."
        case "sha256_mismatch", "crc32_mismatch", "begin_crc32_mismatch", "incomplete":
            "The update did not arrive whole, so the glasses did not write it. Try again."
        case let other?: "The glasses refused the update (\(other))."
        case nil: "The glasses refused the update."
        }
    }

    /// Firmware name and battery, read-only.
    func status() async throws -> Status {
        let version = try await update(kind: 1).json["OsVersion"]?.string
        let battery = try await update(kind: 2).json["BatteryLevel"]?.int
        return Status(firmware: version, battery: battery)
    }
}
