import AVFoundation

/// The microphone as one unbroken stream, for translating while someone is still talking. It
/// keeps what has been said since the last pause, so the sentence so far can be sent again and
/// again as it grows, and nothing is lost between one sentence and the next.
///
/// The audio arrives on the system's own audio thread, so everything here is behind a lock and
/// none of it belongs to the main actor.
///
/// The sound need not be the phone's: one made with `fed` takes what the glasses' microphone
/// heard (`GlassesEars`) through `add` and `quiet`, and cuts it into sentences the same way.
final class LiveMicrophone: @unchecked Sendable {
    struct Moment: Sendable {
        /// Someone has spoken since the last `take()`.
        var spoke = false
        /// Seconds held, and seconds since the last loud moment.
        var seconds = 0.0
        var quiet = 0.0
        /// How loud the last moment was, in decibels below full scale.
        var level: Float = -90

        /// A pause ends a sentence. When people talk over each other there are no pauses, only
        /// dips, so after a few seconds the first short dip will do: pieces end between words,
        /// not in the middle of one, and none runs long.
        var endsSentence: Bool { quiet >= 0.6 || (seconds >= 4 && quiet >= 0.22) || seconds >= 10 }
    }

    static let rate = 16_000.0
    /// Someone is speaking when it is this much louder (decibels) than the room has been, and
    /// louder than the quietest a voice could be. A fixed level does not work: a voice across a
    /// table is far quieter on the phone than the wearer's own.
    static let aboveRoom: Float = 9
    static let faintest: Float = -62
    /// How loud the room is with nobody talking: drops at once to anything quieter, creeps up slowly.
    private var room: Float = 0

    private lazy var engine = AVAudioEngine()
    /// Given its sound from elsewhere, and whether any is coming now.
    private let fed: Bool
    private var feeding = false
    private let lock = NSLock()
    private var samples: [Int16] = []
    /// For one that is fed by the glasses: whether each sample was loud enough there to be the wearer's
    /// (`GlassesAudio.ownQuery`). As long as `samples`; empty for the phone's own microphone.
    private var own: [UInt8] = []
    /// The sentence last cut: how long its file is, and whose it was, as the desktop is told.
    private var cut: (bytes: Int, own: String)?
    private var spoke = false
    private var lastLoud = 0
    /// Off, everything heard is thrown away but the last moment: the microphone is only being held.
    private var capturing = false
    /// Keeping everything, quiet stretches too: a voice sample, not a sentence.
    private var whole = false
    private var heard = false
    private var lastLevel: Float = -90

    /// The most a voice sample may run to, so one that is never collected does not grow for ever.
    static let longest = 60.0

    /// Start or stop keeping what is heard. Either way what was held is dropped. `whole` keeps
    /// the quiet before and between words as well, for a sample of someone's voice.
    func capture(_ on: Bool, whole: Bool = false) {
        lock.lock()
        defer { lock.unlock() }
        capturing = on
        self.whole = on && whole
        own.removeAll(keepingCapacity: true)
        samples.removeAll(keepingCapacity: true)
        spoke = false
        lastLoud = 0
    }

    init(fed: Bool = false) {
        self.fed = fed
    }

    /// For one that is fed: sound is coming, or has stopped coming.
    func feeding(_ on: Bool) {
        lock.lock()
        defer { lock.unlock() }
        feeding = on
    }

    func start() throws {
        guard !fed else { return feeding(true) }
        let input = engine.inputNode
        let from = input.outputFormat(forBus: 0)
        guard from.sampleRate > 0, from.channelCount > 0,
              let to = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Self.rate, channels: 1, interleaved: true)
        else { throw RNLink.Failure("The phone's microphone is busy.") }
        Crumbs.mark("microphone: tap, input is \(from.sampleRate) Hz x\(from.channelCount)")
        let pipe = Pipe(to: to)
        // No format is named for the tap: it takes whatever the microphone gives at that moment,
        // and each buffer says what it is. Naming one that has since changed is an error iOS
        // answers by ending the app.
        input.installTap(onBus: 0, bufferSize: 2048, format: nil) { [weak self] buffer, _ in
            guard let self, let chunk = pipe.convert(buffer) else { return }
            self.add(chunk)
        }
        Crumbs.mark("microphone: starting the engine")
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw error
        }
    }

    func stop() {
        guard !fed else { return feeding(false) }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
    }

    var running: Bool {
        guard fed else { return engine.isRunning }
        lock.lock()
        defer { lock.unlock() }
        return feeding
    }

    /// Time in which nothing was recorded because nobody spoke (the glasses leave it out): it
    /// counts as quiet for finding where a sentence ends, and says nothing about how loud the room is.
    func quiet(_ count: Int) {
        guard count > 0 else { return }
        lock.lock()
        defer { lock.unlock() }
        keep([Int16](repeating: 0, count: count), speaking: false, own: nil)
    }

    /// A moment of sound, about 40 ms of it: the room's level is followed at that pace. `own`
    /// is whether the wearer was speaking in each 20 ms of it, where the glasses said.
    func add(_ chunk: [Int16], own: [Bool]? = nil) {
        var sum = 0.0
        for sample in chunk { sum += Double(sample) * Double(sample) }
        let level = Float(10 * log10(max(sum / Double(max(chunk.count, 1)), 1) / (32768.0 * 32768.0)))
        lock.lock()
        defer { lock.unlock() }
        if !heard {
            heard = true
            room = level
            Crumbs.mark("microphone: first audio arrived")
        }
        // About 25 pieces arrive a second, so the room's level rises half a decibel a second at most.
        room = level < room ? level : min(room + 0.02, level)
        let speaking = level > max(room + Self.aboveRoom, Self.faintest)
        lastLevel = level
        keep(chunk, speaking: speaking, own: own)
    }

    /// Whose the sentence in `audio` was, if it is the one `wav(clear: true)` last gave and
    /// the glasses said: what goes to the desktop with it. Asked once.
    func own(of audio: Data) -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard let last = cut, last.bytes == audio.count else { return nil }
        cut = nil
        return last.own
    }

    /// Called with the lock held.
    private func keep(_ chunk: [Int16], speaking: Bool, own marks: [Bool]?) {
        // Whose each sample is goes beside it, and is cut at the front as the samples are.
        if fed, !whole {
            for at in 0..<chunk.count {
                let frame = at / GlassesAudio.frameSamples
                own.append(marks.map { frame < $0.count && $0[frame] ? GlassesAudio.ownYes : GlassesAudio.ownNo } ?? GlassesAudio.ownUnknown)
            }
        }
        defer {
            if own.count > samples.count { own.removeFirst(own.count - samples.count) }
        }
        if whole {
            if samples.count < Int(Self.rate * Self.longest) { samples.append(contentsOf: chunk) }
            if speaking {
                spoke = true
                lastLoud = samples.count
            }
            return
        }
        samples.append(contentsOf: chunk)
        if !capturing {
            if samples.count > Int(Self.rate * 0.35) { samples.removeFirst(samples.count - Int(Self.rate * 0.35)) }
            return
        }
        if speaking {
            spoke = true
            lastLoud = samples.count
        } else if !spoke, samples.count > Int(Self.rate * 0.5) {
            // Nobody is talking: keep only the last moment, so the first word is not clipped.
            samples.removeFirst(samples.count - Int(Self.rate * 0.35))
        }
    }

    var moment: Moment {
        lock.lock()
        defer { lock.unlock() }
        return Moment(spoke: spoke, seconds: Double(samples.count) / Self.rate, quiet: Double(samples.count - lastLoud) / Self.rate, level: lastLevel)
    }

    /// What has been said so far, as a WAV file; `clear` starts the next sentence.
    func wav(clear: Bool) -> Data {
        lock.lock()
        let held = samples
        if clear {
            cut = GlassesAudio.ownQuery(own).map { (44 + held.count * 2, $0) }
            own.removeAll(keepingCapacity: true)
            samples.removeAll(keepingCapacity: true)
            spoke = false
            lastLoud = 0
        }
        lock.unlock()
        var file = Data(capacity: 44 + held.count * 2)
        func put32(_ value: Int) { withUnsafeBytes(of: UInt32(value).littleEndian) { file.append(contentsOf: $0) } }
        func put16(_ value: Int) { withUnsafeBytes(of: UInt16(value).littleEndian) { file.append(contentsOf: $0) } }
        file.append(contentsOf: Array("RIFF".utf8)); put32(36 + held.count * 2)
        file.append(contentsOf: Array("WAVEfmt ".utf8)); put32(16); put16(1); put16(1)
        put32(Int(Self.rate)); put32(Int(Self.rate) * 2); put16(2); put16(16)
        file.append(contentsOf: Array("data".utf8)); put32(held.count * 2)
        held.withUnsafeBufferPointer { file.append(UnsafeBufferPointer(start: UnsafeRawPointer($0.baseAddress)?.assumingMemoryBound(to: UInt8.self), count: held.count * 2)) }
        return file
    }

    /// Turns what the microphone gives into 16 kHz mono. Used only from the audio thread.
    private final class Pipe: @unchecked Sendable {
        private var converter: AVAudioConverter?
        private var from: AVAudioFormat?
        private let to: AVAudioFormat

        init(to: AVAudioFormat) {
            self.to = to
        }

        private var told = false

        func convert(_ buffer: AVAudioPCMBuffer) -> [Int16]? {
            if !told {
                told = true
                Crumbs.mark("microphone: first buffer, \(buffer.format.sampleRate) Hz x\(buffer.format.channelCount), \(buffer.frameLength) frames")
            }
            // The microphone's format is whatever this buffer says, and it can change under way.
            if from != buffer.format {
                from = buffer.format
                converter = AVAudioConverter(from: buffer.format, to: to)
            }
            guard let converter, buffer.format.sampleRate > 0, buffer.frameLength > 0 else { return nil }
            let room = AVAudioFrameCount(Double(buffer.frameLength) * to.sampleRate / buffer.format.sampleRate) + 32
            guard let out = AVAudioPCMBuffer(pcmFormat: to, frameCapacity: room) else { return nil }
            let fed = Fed()
            var problem: NSError?
            converter.convert(to: out, error: &problem) { _, status in
                if fed.done {
                    status.pointee = .noDataNow
                    return nil
                }
                fed.done = true
                status.pointee = .haveData
                return buffer
            }
            guard problem == nil, out.frameLength > 0, let data = out.int16ChannelData else { return nil }
            return Array(UnsafeBufferPointer(start: data[0], count: Int(out.frameLength)))
        }

        private final class Fed: @unchecked Sendable { var done = false }
    }
}
