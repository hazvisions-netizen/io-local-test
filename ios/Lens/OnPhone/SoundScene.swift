import AVFoundation
import SoundAnalysis

/// What else there is in the sound of a sentence: music under the speech, or a song. Told by the sound classifier that is part of
/// iOS and runs on the phone (`SNClassifierIdentifier.version1`). It knows 303 kinds of sound, among them "speech", "music" and
/// "singing", and none for a television, a radio, a podcast or a loudspeaker: that something was played is only ever inferred.
struct SoundScene: Sendable, Equatable {
    /// How much of it, 0 to 1, was speech, speech with music under it, and music or singing with no speech.
    var speech = 0.0, under = 0.0, song = 0.0

    /// As the relay takes it (?sound=, relay/media.mjs): whole numbers out of 100.
    var query: String { [speech, under, song].map { String(Int(($0 * 100).rounded())) }.joined(separator: ".") }

    /// Measured on made-up sound, a second at a time: speech alone comes out at 0.14 for music, and above 0.3 in 5 of 100
    /// seconds; with music 18 dB under the speech, 71 to 97 of 100 seconds are above it.
    static let there = 0.3, plainly = 0.5

    /// From how sure it was of each in every second.
    init(_ seconds: [(speech: Double, music: Double)]) {
        guard !seconds.isEmpty else { return }
        func part(_ holds: (Double, Double) -> Bool) -> Double { Double(seconds.count { holds($0.speech, $0.music) }) / Double(seconds.count) }
        speech = part { speech, _ in speech >= Self.there }
        under = part { speech, music in speech >= Self.there && music >= Self.there }
        song = part { speech, music in speech < Self.there && music >= Self.plainly }
    }

    private static let queue = DispatchQueue(label: "lens.sound-scene", qos: .utility)

    /// Looks through 16 kHz samples. Nil where there is no classifier, it fails, or there is less than a second.
    static func look(_ samples: [Int16]) async -> SoundScene? {
        guard samples.count >= SilenceGate.rate else { return nil }
        return await withCheckedContinuation { done in queue.async { done.resume(returning: classify(samples)) } }
    }

    private static func classify(_ samples: [Int16]) -> SoundScene? {
        guard let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(SilenceGate.rate), channels: 1, interleaved: true),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let request = try? SNClassifySoundRequest(classifierIdentifier: .version1) else { return nil }
        buffer.frameLength = buffer.frameCapacity
        samples.withUnsafeBufferPointer { buffer.int16ChannelData?[0].update(from: $0.baseAddress!, count: samples.count) }
        request.windowDuration = CMTime(value: 1, timescale: 1)
        request.overlapFactor = 0
        let analyzer = SNAudioStreamAnalyzer(format: format)
        let seen = Seen()
        guard (try? analyzer.add(request, withObserver: seen)) != nil else { return nil }
        analyzer.analyze(buffer, atAudioFramePosition: 0)
        // Returns when all of it has been looked at.
        analyzer.completeAnalysis()
        return seen.failed || seen.seconds.isEmpty ? nil : SoundScene(seen.seconds)
    }

    private final class Seen: NSObject, SNResultsObserving {
        var seconds: [(speech: Double, music: Double)] = []
        var failed = false
        func request(_ request: any SNRequest, didProduce result: any SNResult) {
            guard let result = result as? SNClassificationResult else { return }
            func sure(_ name: String) -> Double { result.classification(forIdentifier: name)?.confidence ?? 0 }
            seconds.append((sure("speech"), max(sure("music"), sure("singing"))))
        }
        func request(_ request: any SNRequest, didFailWithError error: any Error) { failed = true }
    }
}
