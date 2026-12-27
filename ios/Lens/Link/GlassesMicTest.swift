import Foundation

/// The test Orange records from its microphone when asked, fetched whole and handed to the desktop.
///
/// A test is one clip, or as many as the glasses say (a firmware that tried the microphones'
/// regulator pin both ways made two). The glasses give a clip a few hundred bytes at a time,
/// every answer saying how long the whole clip is and what its checksum should be. The phone
/// only carries: a clip goes to the desktop as it came and is not kept here.
enum GlassesMicTest {
    /// The most a clip may be: what the desktop takes.
    static let most = 2 * 1024 * 1024

    struct Clip: Sendable, Equatable {
        /// 16-bit little-endian samples, one channel.
        let samples: Data
        /// Samples a second as the glasses measured them, in thousandths (16000123 is 16000.123 Hz).
        let millihertz: Int
        /// 1: read on a timer's interrupt, nothing missed. 2: read by polling, so there may be gaps.
        let how: Int
        /// Which clip of a test with two, when the glasses say: "found", the regulator pin as
        /// they found it, or "high", the pin driven high.
        var pin: String? = nil
        /// How many clips the test it is from has.
        var clips = 1
        /// A two-channel clip: which pair of pickups (0 to 4), their samples in turn. `nil` for
        /// the ordinary one-channel clip.
        var pair: Int? = nil

        var rate: Double { Double(millihertz) / 1000 }
        var seconds: Double { millihertz > 0 ? Double(samples.count / 2) * 1000 / Double(millihertz) : 0 }
    }

    /// What every answer says about the clip as a whole. It is the same in each, or the clip changed.
    private struct Shape: Equatable {
        let total: Int
        let crc: UInt32
        let millihertz: Int
        let how: Int

        init?(_ answer: RNLink.Envelope) {
            guard let total = answer.json["total"]?.int, total > 0, total % 2 == 0, total <= GlassesMicTest.most,
                  let crc = answer.json["crc"]?.int.flatMap({ UInt32(exactly: $0) }) else { return nil }
            // The rate to the thousandth when the glasses give it; else the whole number they give.
            guard let millihertz = answer.json["mrate"]?.int ?? answer.json["rate"]?.int.map({ $0 * 1000 }), millihertz > 0 else { return nil }
            self.total = total
            self.crc = crc
            self.millihertz = millihertz
            how = answer.json["how"]?.int ?? 0
        }
    }

    /// CRC-32 as zlib computes it, which is what the glasses send for the whole clip.
    static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                crc = crc & 1 != 0 ? (crc >> 1) ^ 0xEDB8_8320 : crc >> 1
            }
        }
        return ~crc
    }

    /// The most clips a test is ever taken to have.
    static let mostClips = 4

    /// A clip's name in front of what is said about it.
    static func label(_ pin: String?) -> String {
        switch pin {
        case "found": "Pin as found"
        case "high": "Pin high"
        default: "Clip"
        }
    }

    /// Asks the glasses to record a test now, and returns how long until it should be
    /// ready. The glasses tell the wearer to talk on their own display.
    static func start(_ session: GlassesSession, pair: Int? = nil) async throws -> Duration {
        let answer: RNLink.Envelope
        do {
            answer = try await session.micTestStart(pair: pair)
        } catch let failure as RNLink.Failure where failure.message == "The glasses did not answer." {
            throw RNLink.Failure("The glasses did not answer. Update Orange, then try again.")
        }
        guard answer.json["ok"]?.int == 1 else {
            switch answer.json["err"]?.string {
            case "early": throw RNLink.Failure("Wait a minute after the glasses restart, then try again.")
            case "update": throw RNLink.Failure("The glasses are receiving an update. Try again when it has finished.")
            case "busy": throw RNLink.Failure("The glasses are already recording a test. Try again in a few seconds.")
            case "blocked": throw RNLink.Failure("An earlier microphone test was cut short by a restart, so the glasses will not record another for now. Send the glasses' log from here.")
            case "unsupported": throw RNLink.Failure("The firmware on the glasses cannot record a microphone test. Update Orange, then try again.")
            case "pair": throw RNLink.Failure("The firmware on the glasses does not know that pair of microphones. Update Orange, then try again.")
            case let other?: throw RNLink.Failure("The glasses would not record a microphone test (\(other)).")
            case nil: throw RNLink.Failure("The glasses would not record a microphone test.")
            }
        }
        return .milliseconds(min(max(answer.json["ms"]?.int ?? 9500, 0), 30000))
    }

    /// Fetches clip `index` (0 or 1). `progress` is told how much has come, 0 to 1. `pause` is how
    /// long to wait before asking again while the glasses are still recording.
    static func pull(
        _ session: GlassesSession, clip index: Int = 0, pause: Duration = .seconds(1),
        progress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws -> Clip {
        var changed = 0   // times the clip turned into another one part way
        var damaged = 0   // times it arrived whole and did not match its checksum
        while true {
            var clip = Data()
            var shape: Shape?
            var stalls = 0, recording = 0
            var another = false
            var named: String?
            var count = 1
            var pair: Int?
            progress(0)
            while shape.map({ clip.count < $0.total }) ?? true {
                try Task.checkCancellation()
                let answer: RNLink.Envelope
                do {
                    answer = try await session.micClip(from: clip.count, clip: index)
                } catch let failure as RNLink.Failure where failure.message == "The glasses did not answer." {
                    stalls += 1
                    // Silence from the very start is firmware from before it had a clip to give.
                    if shape == nil, stalls >= 2 { throw RNLink.Failure("The glasses did not answer. Update Orange, then try again.") }
                    if stalls >= 4 { throw RNLink.Failure("The glasses stopped answering part way through. Bring the phone closer and try again.") }
                    continue
                }
                guard answer.json["ok"]?.int == 1 else {
                    switch answer.json["err"]?.string {
                    case "busy":
                        recording += 1
                        guard recording <= 20 else { throw RNLink.Failure("The glasses are still recording. Try again in a moment.") }
                        try await Task.sleep(for: pause)
                        continue
                    case "none":
                        throw RNLink.Failure("The glasses have no such clip to send: the test did not finish, or it was given up for an update.")
                    case "unsupported":
                        throw RNLink.Failure("The firmware on the glasses records no microphone test. Update Orange, then try again.")
                    case let other?:
                        throw RNLink.Failure("The glasses would not send the microphone test (\(other)).")
                    case nil:
                        throw RNLink.Failure("The glasses would not send the microphone test.")
                    }
                }
                guard let now = Shape(answer) else { throw RNLink.Failure("The glasses described a microphone test this app cannot read.") }
                if let shape, shape != now {
                    // A new clip was recorded over the one being fetched.
                    another = true
                    break
                }
                shape = now
                named = answer.json["pin"]?.string
                pair = answer.json["pair"]?.int
                count = min(max(answer.json["clips"]?.int ?? 1, 1), mostClips)
                let size = answer.data.count
                // The matcher only takes an answer for the byte asked for; a piece that is empty,
                // too long or not the size it says is asked for again.
                guard size > 0, size <= 480, answer.json["size"]?.int == size, clip.count + size <= now.total else {
                    stalls += 1
                    guard stalls < 4 else { throw RNLink.Failure("The glasses sent pieces of the microphone test that do not fit together.") }
                    continue
                }
                stalls = 0
                clip.append(answer.data)
                progress(Double(clip.count) / Double(now.total))
            }
            if another {
                changed += 1
                guard changed <= 1 else { throw RNLink.Failure("The microphone test kept changing while it was being fetched. Try again.") }
                continue
            }
            guard let shape else { continue }
            if clip.count == shape.total, crc32(clip) == shape.crc {
                return Clip(samples: clip, millihertz: shape.millihertz, how: shape.how, pin: named, clips: count, pair: pair)
            }
            damaged += 1
            guard damaged < 3 else { throw RNLink.Failure("The microphone test did not arrive whole: its checksum does not match. Bring the phone closer and try again.") }
        }
    }

    /// What the desktop says once it has kept the clip. How many words it heard, never which.
    struct Kept: Decodable, Sendable, Equatable {
        let ok: Bool
        let seconds: Double
        let rate: Double
        let how: Int
        let pin: String?
        let words: Int
        let speech: Bool
        let file: String
        /// False when the desktop kept the clip and its speech server could not be asked.
        let transcribed: Bool?
        let note: String?
    }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 120
        config.waitsForConnectivity = false
        config.httpCookieAcceptPolicy = .never
        config.urlCache = nil
        return URLSession(configuration: config)
    }()

    /// Hands the clip to the relay on the desktop, which keeps it and has it transcribed there.
    /// `version` is what the glasses call their firmware, when it is known.
    static func send(_ clip: Clip, version: String?, to base: URL) async throws -> Kept {
        guard var parts = URLComponents(url: base, resolvingAgainstBaseURL: false) else { throw RNLink.Failure("The desktop's address is not usable.") }
        parts.path = "/api/mic-test"
        parts.queryItems = [URLQueryItem(name: "mrate", value: String(clip.millihertz)), URLQueryItem(name: "how", value: String(clip.how))]
            + (version.map { [URLQueryItem(name: "version", value: $0)] } ?? [])
            + (clip.pin.map { [URLQueryItem(name: "pin", value: $0)] } ?? [])
        guard let url = parts.url else { throw RNLink.Failure("The desktop's address is not usable.") }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let data: Data, response: URLResponse
        do {
            (data, response) = try await session.upload(for: request, from: clip.samples)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw RNLink.Failure("Your desktop could not be reached, so the microphone test was not sent.")
        }
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let why = (try? JSONDecoder().decode([String: String].self, from: data))?["error"] ?? ""
            throw RNLink.Failure(why.isEmpty ? "The desktop did not take the microphone test." : "The desktop did not take the microphone test: \(why)")
        }
        guard let kept = try? JSONDecoder().decode(Kept.self, from: data) else {
            throw RNLink.Failure("The desktop's answer about the microphone test could not be read.")
        }
        return kept
    }

    /// The pairs the glasses can record, as the wearer is told of them.
    static let pairNames = ["Left twice", "Left and front", "Left and bone conduction", "Left and right", "Left and right 2"]

    /// What the desktop says of a two-channel clip: how loud each was and how many words it
    /// heard in each (never which), and what the two have to do with each other.
    struct PairKept: Decodable, Sendable, Equatable {
        struct Channel: Decodable, Sendable, Equatable {
            let rms: Double
            let rmsDb: Double?
            let words: Int
            let transcribed: Bool?
        }
        let pair: Int
        let channels: [Channel]
        /// How alike the two are at their best lag (1 is the same), and that lag in samples.
        let alike: Double?
        let lag: Double?
        let alikeLow: Double?
        let lagLow: Double?
        let loudnessAlike: Double?
        /// The second against the first, in decibels.
        let levelDb: Double?
    }

    /// Hands a two-channel clip to the desktop. `who` is who was asked to talk: "wearer" or "other".
    static func sendPair(_ clip: Clip, who: String, version: String?, to base: URL) async throws -> PairKept {
        guard let pair = clip.pair, var parts = URLComponents(url: base, resolvingAgainstBaseURL: false) else {
            throw RNLink.Failure("The glasses recorded one microphone only. Update Orange, then try again.")
        }
        parts.path = "/api/mic-test"
        parts.queryItems = [
            URLQueryItem(name: "mrate", value: String(clip.millihertz)), URLQueryItem(name: "how", value: String(clip.how)),
            URLQueryItem(name: "pair", value: String(pair)), URLQueryItem(name: "who", value: who),
        ] + (version.map { [URLQueryItem(name: "version", value: $0)] } ?? [])
        guard let url = parts.url else { throw RNLink.Failure("The desktop's address is not usable.") }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let data: Data, response: URLResponse
        do {
            (data, response) = try await session.upload(for: request, from: clip.samples)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw RNLink.Failure("Your desktop could not be reached, so the microphone test was not sent.")
        }
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let kept = try? JSONDecoder().decode(PairKept.self, from: data), kept.channels.count == 2 else {
            throw RNLink.Failure("The desktop did not take the two-microphone test. Update the relay on the desktop, then try again.")
        }
        return kept
    }

    /// One line for a pair: levels, words, and what is between the two.
    static func pairLine(_ kept: PairKept, who: String) -> String {
        let name = pairNames.indices.contains(kept.pair) ? pairNames[kept.pair] : "Pair \(kept.pair)"
        let level = { (channel: PairKept.Channel) in
            (channel.rmsDb.map { String(format: "%.0f dB", $0) } ?? "silent") + ", \(channel.words) words"
        }
        var parts = ["\(name), \(who == "wearer" ? "you talking" : "someone else talking"): first \(level(kept.channels[0])); second \(level(kept.channels[1]))"]
        if let difference = kept.levelDb { parts.append(String(format: "second %+.1f dB", difference)) }
        if let alike = kept.alike, let lag = kept.lag {
            parts.append(String(format: "alike %.2f at %+.1f samples", alike, lag))
        } else {
            parts.append("one of them is flat")
        }
        return parts.joined(separator: "; ") + "."
    }

    /// What the desktop says about a minute of listening it was sent.
    struct StreamKept: Decodable, Sendable, Equatable {
        let seconds: Double
        let words: Int
        let transcribed: Bool?
    }

    /// Hands the desktop a stretch of what the glasses heard while listening, as the sentence
    /// finder was given it: 16-bit samples at 16 kHz, with silence where the glasses recorded
    /// nothing. `gaps` says where that silence is: "start+length" in milliseconds, with commas.
    static func sendStream(_ samples: Data, gaps: String, version: String?, to base: URL) async throws -> StreamKept {
        guard var parts = URLComponents(url: base, resolvingAgainstBaseURL: false) else { throw RNLink.Failure("The desktop's address is not usable.") }
        parts.path = "/api/mic-test"
        parts.queryItems = [URLQueryItem(name: "mrate", value: "16000000"), URLQueryItem(name: "how", value: "stream")]
            + (gaps.isEmpty ? [] : [URLQueryItem(name: "gaps", value: gaps)])
            + (version.map { [URLQueryItem(name: "version", value: $0)] } ?? [])
        // A plus sign in a query is read as a space unless it is written out.
        parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = parts.url else { throw RNLink.Failure("The desktop's address is not usable.") }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let data: Data, response: URLResponse
        do {
            (data, response) = try await session.upload(for: request, from: samples)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw RNLink.Failure("Your desktop could not be reached, so what the glasses heard was not sent.")
        }
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let kept = try? JSONDecoder().decode(StreamKept.self, from: data)
        else { throw RNLink.Failure("The desktop did not take what the glasses heard.") }
        return kept
    }

    /// One line for the phone: how long, how fast, how it was read and whether speech was
    /// found; and in front of that which clip it is, when the test has more than one.
    static func line(_ clip: Clip, _ kept: Kept) -> String {
        let read = switch clip.how {
        case 1: "read without gaps"
        case 2: "read by polling, so it may have gaps"
        default: "read in a way the glasses did not name"
        }
        let heard: String
        if kept.transcribed == false {
            heard = "The desktop kept it but could not transcribe it" + (kept.note.map { ": \($0)" } ?? ".")
        } else if kept.speech {
            heard = "Speech recognised: yes, \(kept.words) word\(kept.words == 1 ? "" : "s")."
        } else {
            heard = "Speech recognised: no, 0 words."
        }
        return (clip.clips > 1 ? label(clip.pin) + ": " : "") + String(format: "%.1f s at %.1f Hz, ", clip.seconds, clip.rate) + read + ". " + heard
    }
}
