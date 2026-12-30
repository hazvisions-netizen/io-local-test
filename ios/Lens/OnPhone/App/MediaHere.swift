import SwiftUI

/// Joins the rule for television, radio and recordings to the app: with a relay the phone only says what else was in the sound
/// and the relay judges; without one it is judged here.
enum MediaHere {
    static let ear: MediaEar = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
        return MediaEar(file: base.appendingPathComponent("heard/media-learnt.json"))
    }()

    private static var on: Bool { LensDefaults.leaveOutMedia.value() }

    /// What goes to the relay with a WAV file, plain or packed (`PackedSound`). An older relay takes no notice.
    static func query(_ audio: Data) async -> [URLQueryItem] {
        guard on else { return [URLQueryItem(name: "media", value: "0")] }
        // One that waited for the relay is packed.
        return await SoundScene.look(PackedSound.samples(audio)).map { [URLQueryItem(name: "sound", value: $0.query)] } ?? []
    }

    /// A sentence heard without a relay.
    static func isMedia(_ sentence: HeardSentence, _ text: String) async -> Bool {
        guard on else { return false }
        return ear.take(.heard(sentence.samples, own: sentence.own, text: text, at: sentence.began, scene: await SoundScene.look(sentence.samples)))
    }

    /// The lines of sound the glasses had kept. Whose voice it was is not known of those.
    static func scene(_ lines: [KeptText.Line], _ stretch: KeptStretch) async -> [KeptText.Line] {
        guard on, !lines.isEmpty else { return lines }
        let scene = await SoundScene.look(stretch.samples), whole = MediaLine.heard(stretch.samples, own: nil, text: "", at: lines[0].at, scene: scene)
        let letters = Double(max(1, lines.reduce(0) { $0 + $1.text.count }))
        return lines.map { line in
            var line = line, heard = whole
            (heard.at, heard.seconds) = (line.at, stretch.seconds * Double(line.text.count) / letters)
            line.heard = heard
            return line
        }
    }
}

/// The switch, on the page where listening is set.
struct MediaSwitch: View {
    @AppStorage(LensDefaults.leaveOutMedia.key) private var on = LensDefaults.leaveOutMedia.comes

    var body: some View {
        Toggle(isOn: $on) {
            RowLabel(symbol: "tv", title: "Leave out TV and podcasts",
                     detail: "What sounds like television, radio, a podcast or a song is kept in grey, and nothing is made of it. It can be wrong: one tap on the line puts it right.", leads: false)
        }
    }
}

/// Words that were heard, grey when they were taken for media, with the one tap that says otherwise.
struct MediaLineText: View {
    let text: String
    let media: Bool
    let correct: () -> Void

    var body: some View {
        if media {
            VStack(alignment: .leading, spacing: 6) {
                Text(text).textSelection(.enabled).foregroundStyle(.secondary).opacity(0.7)
                Button("This was real", systemImage: "arrow.uturn.backward", action: correct)
                    .font(.footnote).buttonStyle(.borderless)
                    .accessibilityHint("Taken for television, radio or a recording. Counts it as your day again.")
            }
        } else {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                Button("This was TV or a recording", systemImage: "tv", action: correct)
                    .labelStyle(.iconOnly).font(.footnote).buttonStyle(.borderless).foregroundStyle(Theme.dim)
            }
        }
    }
}

/// What all-day listening heard, as `TranscriptText` shows it, with what was taken for television, radio or a recording in grey.
struct HeardTranscript: View {
    private struct Turn: Identifiable {
        let id: Int
        let speaker: String
        let media: Bool
        var text: String
        /// The place of its first line in the record.
        let first: Int
    }

    let meeting: Meeting
    let changed: (Meeting) -> Void
    @State private var problem: String?
    @State private var working = false

    private var times: [(at: Date, media: Bool)] {
        meeting.segments.map { (ISO8601DateFormatter.relay.date(from: $0.at) ?? ISO8601DateFormatter().date(from: $0.at) ?? .distantPast, $0.media == true) }
    }

    /// A new one for each voice, each change to or from grey, and after two quiet minutes.
    private var turns: [Turn] {
        var (made, times) = ([Turn](), times)
        times.append((.distantFuture, false))
        for (at, segment) in meeting.segments.enumerated() {
            let speaker = segment.speaker ?? "", media = segment.media == true
            if let last = made.last, last.speaker == speaker, last.media == media, times[at].at.timeIntervalSince(times[at - 1].at) < 120 {
                made[made.count - 1].text += "\n" + segment.text
            } else {
                made.append(Turn(id: at, speaker: speaker, media: media, text: segment.text, first: at))
            }
        }
        return made
    }

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 12) {
            if let problem { ProblemBanner(text: problem) }
            ForEach(turns) { turn in
                VStack(alignment: .leading, spacing: 2) {
                    if !turn.speaker.isEmpty { Text(turn.speaker).font(Theme.label).foregroundStyle(Theme.signal) }
                    MediaLineText(text: turn.text, media: turn.media) { correct(turn) }.font(.callout)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .disabled(working)
    }

    private func correct(_ turn: Turn) {
        let run = MediaRun.around(turn.first, times)
        working = true
        Task {
            defer { working = false }
            do {
                guard let relay = Relay.current else { throw RelayError.badURL }
                changed(try await relay.setMedia(meeting.id, from: meeting.segments[run.lowerBound].at, to: meeting.segments[run.upperBound].at, media: !turn.media))
                problem = nil
            } catch { problem = RelayCall.problem(error) }
        }
    }
}

extension Relay {
    /// Says that what was heard from one line to another was real, or was television, radio or a recording. The record comes back as it is then.
    func setMedia(_ id: String, from: String, to: String, media: Bool) async throws -> Meeting {
        struct Said: Encodable, Sendable { let from: String, to: String, media: Bool }
        var request = try request("/api/meetings/\(id)/media", method: "POST")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return try await send(request, body: JSONEncoder().encode(Said(from: from, to: to, media: media)), timeout: 30)
    }
}
