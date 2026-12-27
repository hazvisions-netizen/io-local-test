import AVFoundation
import Foundation
import Observation
import UIKit
import UserNotifications

/// Records a meeting in short pieces and sends each piece to the relay as it finishes, so the transcript
/// builds while the meeting is still going. Keeps recording with the phone locked (background audio).
@MainActor
@Observable
final class MeetingRecorder {
    static let shared = MeetingRecorder()

    enum Phase: Equatable {
        case idle
        case starting
        case recording
        case finishing
    }

    private(set) var phase: Phase = .idle
    private(set) var meetingID: String?
    private(set) var startedAt: Date?
    private(set) var heard: [String] = []
    private(set) var notes: [Note] = []
    private(set) var waitingUploads = 0
    private(set) var problem: String?
    /// The meeting that just ended, for the screen to show its summary.
    private(set) var finished: Meeting?
    /// All-day listening: no write-up at the end, quiet pieces are not sent, and the desktop replies with
    /// an occasional short line instead of meeting notes.
    private(set) var ambient = false

    /// Seconds of audio per piece. Shorter means the transcript appears sooner; longer transcribes better.
    static let pieceSeconds: UInt64 = 15

    private struct Piece {
        let url: URL
        let seq: Int
        var tries = 0
    }

    private var recorder: AVAudioRecorder?
    private var currentURL: URL?
    private var seq = 0
    private var queue: [Piece] = []
    private var rotation: Task<Void, Never>?
    private var pump: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []
    private var meter: Task<Void, Never>?
    private var loudest: Float = -160
    /// When the piece being recorded began.
    private var began = Date()
    /// True while another app or a call has the microphone and Lens is waiting to get it back.
    private var paused = false
    private static let pausedNotice = "lens.paused"
    /// A piece quieter than this (decibels, 0 is the loudest possible) is thrown away in all-day listening.
    private static let quiet: Float = -42

    private var folder: URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pieces", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// The glasses' microphone is the one listening (`GlassesEars`), so all-day listening leaves
    /// the phone's alone: the session goes on, and what is heard reaches it by way of the cards.
    private(set) var handedOver = false

    /// The glasses' microphone took over, or gave the listening back to the phone's.
    func handOver(_ on: Bool) {
        guard handedOver != on else { return }
        handedOver = on
        guard ambient, phase == .recording else { return }
        if on {
            endPiece()
            startPump()
            clearPause()
        } else {
            resume()
        }
    }

    /// Whether the phone's own microphone is being recorded from now.
    var recordingPhone: Bool { phase != .idle && !(ambient && handedOver) }

    /// The all-day listening session under way, if there is one.
    var listeningID: String? { ambient && phase == .recording ? meetingID : nil }

    /// A sentence that reached the all-day transcript by way of the cards, for "Heard so far".
    func heardByCards(_ text: String) {
        guard listeningID != nil else { return }
        heard = Array((heard + [text]).suffix(40))
    }

    var notifyNotes: Bool {
        get { UserDefaults.standard.object(forKey: "notifyNotes") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "notifyNotes") }
    }

    var liveNotes: Bool {
        get { UserDefaults.standard.object(forKey: "liveNotes") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "liveNotes") }
    }

    // MARK: start and stop

    /// Listening and cards are one thing: while the switch is on and no meeting is being recorded,
    /// what is heard is kept for the day. Called when Lens opens, when the switch goes on, when a
    /// meeting ends, and again a minute after a start that failed, so it never stays off by accident.
    func keepListening() {
        guard ProactiveCards.shared.on, phase == .idle else { return }
        Task { await start(ambient: true) }
    }

    func start(title: String = "", ambient: Bool = false) async {
        // A meeting takes over from all-day listening, which comes back when the meeting ends.
        if !ambient, self.ambient, phase == .recording { await stop() }
        guard phase == .idle else { return }
        self.ambient = ambient
        phase = .starting
        if ambient { ProactiveCards.shared.on = true }
        problem = nil
        finished = nil
        heard = []
        notes = []
        seq = 0
        queue = []
        waitingUploads = 0

        guard await AVAudioApplication.requestRecordPermission() else {
            fail("Lens needs the microphone. Allow it in Settings > Lens.")
            return
        }
        guard let relay = Relay.current else {
            fail(RelayError.badURL.localizedDescription)
            return
        }
        do {
            let glasses = ambient && handedOver
            if !glasses { try activate() }
            let meeting = try await relay.startMeeting(title: title, ambient: ambient)
            meetingID = meeting.id
            startedAt = Date()
            if !glasses { try beginPiece() }
        } catch {
            fail((error as? RelayError)?.localizedDescription ?? "Could not start recording: \(error.localizedDescription)")
            return
        }
        if notifyNotes || ambient {
            _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert])
        }
        meter = Task { [weak self] in
            var ticks = 0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard let self else { return }
                ticks += 1
                // Every five seconds, check the microphone is still ours and take it back if it is not.
                if ticks % 10 == 0 { self.resume() }
                guard let recorder = self.recorder else { continue }
                recorder.updateMeters()
                self.loudest = max(self.loudest, recorder.averagePower(forChannel: 0))
            }
        }
        watchInterruptions()
        phase = .recording
        if ambient {
            // Asks for Reminders access the first time, then tells the desktop what is coming up.
            Task { if await RemindersBridge.shared.allowed() { await RemindersBridge.shared.sync() } }
        }
        rotation = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: Self.pieceSeconds * 1_000_000_000)
                guard !Task.isCancelled, let self, self.phase == .recording else { return }
                self.rotate()
            }
        }
    }

    func stop() async {
        guard phase == .recording, let id = meetingID, let relay = Relay.current else { return }
        phase = .finishing
        rotation?.cancel()
        rotation = nil
        meter?.cancel()
        meter = nil
        endPiece()
        unwatch()
        clearPause()
        // The glasses' microphone may be held ready on the same audio session: leave it going.
        if !PhoneMicrophone.shared.holding {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
        // Let the remaining pieces go up before asking for the summary.
        startPump()
        await pump?.value
        do {
            let ended = try await relay.finish(id)
            finished = ambient ? nil : ended
        } catch {
            problem = (error as? RelayError)?.localizedDescription ?? error.localizedDescription
        }
        if waitingUploads > 0 {
            problem = "\(waitingUploads) piece(s) of audio could not be sent and are missing from the transcript."
            discardQueue()
        }
        meetingID = nil
        startedAt = nil
        phase = .idle
        if !ambient { keepListening() }
    }

    private func fail(_ message: String) {
        problem = message
        recorder?.stop()
        recorder = nil
        meetingID = nil
        startedAt = nil
        phase = .idle
        guard ambient else { return }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(60))
            self?.keepListening()
        }
    }

    // MARK: pieces

    /// Mixes with other apps instead of taking the microphone from them, so music keeps playing and another
    /// app starting audio does not stop Lens. A mixing session can also be switched back on while Lens is
    /// in the background, which is what makes recovery possible with the phone locked.
    private func activate() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .default, options: [.mixWithOthers, .defaultToSpeaker, .allowBluetoothA2DP])
        try session.setActive(true)
    }

    /// Starts recording again if it has stopped for any reason. Safe to call at any time.
    private func resume() {
        guard phase == .recording, recorder?.isRecording != true, !(ambient && handedOver) else { return }
        endPiece()
        startPump()
        do {
            try activate()
            try beginPiece()
            clearPause()
        } catch {
            if !paused { LinkJournal.note("the microphone would not start again: \(Self.reason(error))") }
            pause()
        }
    }

    private func pause() {
        guard !paused else { return }
        paused = true
        problem = "Paused: another app or a call has the microphone. Lens picks up again on its own."
        // If Lens has still not recovered in a minute, say so; iOS delivers this even while Lens is frozen.
        let content = UNMutableNotificationContent()
        content.body = "Lens stopped listening because something else is using the microphone. Open Lens if it does not pick up again."
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 60, repeats: false)
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: Self.pausedNotice, content: content, trigger: trigger))
    }

    private func clearPause() {
        guard paused else { return }
        paused = false
        problem = nil
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [Self.pausedNotice])
        center.removeDeliveredNotifications(withIdentifiers: [Self.pausedNotice])
    }

    private func beginPiece() throws {
        let url = folder.appendingPathComponent("\(UUID().uuidString).m4a")
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 32_000,
        ]
        let next = try AVAudioRecorder(url: url, settings: settings)
        next.isMeteringEnabled = true
        guard next.record() else {
            try? FileManager.default.removeItem(at: url)
            throw RelayError.server(0, "The microphone is busy.")
        }
        loudest = -160
        began = Date()
        recorder = next
        currentURL = url
    }

    private func endPiece() {
        recorder?.stop()
        recorder = nil
        if let url = currentURL {
            if ambient, loudest < Self.quiet || !ProactiveCards.shared.mayKeep || ListeningPause.shared.touched(since: began)
                || ProactiveCards.shared.fed(since: began) {
                // Nobody spoke: don't send it, so the desktop isn't transcribing silence all day.
                // Or the wearer paused listening for some part of it: a piece is kept whole or not
                // at all. Or cards are on, and every sentence in it has already gone to the
                // desktop and into the day's transcript that way. A meeting recorded by hand is
                // none of these: it was asked for, and a pause does not touch it.
                try? FileManager.default.removeItem(at: url)
            } else {
                queue.append(Piece(url: url, seq: seq))
                seq += 1
                waitingUploads = queue.count
            }
        }
        currentURL = nil
    }

    /// Ends this piece and starts the next. The next one starts first: with the phone locked,
    /// iOS lets an app keep a microphone it is using but not take it up again once it has let go,
    /// and for the moment between two pieces nothing would be using it.
    private func rotate() {
        guard !(ambient && handedOver) else { return }
        let old = recorder
        let oldURL = currentURL
        let oldLoudest = loudest
        let oldBegan = began
        do {
            try beginPiece()
        } catch {
            LinkJournal.note("the next piece of audio would not start: \(Self.reason(error))")
            recorder = old
            currentURL = oldURL
            loudest = oldLoudest
            began = oldBegan
            endPiece()
            resume()
            startPump()
            return
        }
        let next = recorder
        let nextURL = currentURL
        let nextBegan = began
        recorder = old
        currentURL = oldURL
        loudest = oldLoudest
        began = oldBegan
        endPiece()
        recorder = next
        currentURL = nextURL
        loudest = -160
        began = nextBegan
        startPump()
    }

    private static func reason(_ error: any Error) -> String {
        let ns = error as NSError
        return "\(ns.domain) \(ns.code): \(ns.localizedDescription)"
    }

    // MARK: uploads

    private func startPump() {
        guard pump == nil else { return }
        pump = Task { [weak self] in
            await self?.drain()
            self?.pump = nil
        }
    }

    private func drain() async {
        guard let relay = Relay.current, let id = meetingID else { return }
        while var piece = queue.first {
            guard let audio = try? Data(contentsOf: piece.url) else {
                queue.removeFirst()
                continue
            }
            do {
                let result = try await relay.upload(audio, to: id, seq: piece.seq, notes: liveNotes || ambient,
                                                    known: ambient && ProactiveCards.shared.namedOnly)
                try? FileManager.default.removeItem(at: piece.url)
                queue.removeFirst()
                if !result.text.isEmpty { heard = Array((heard + [result.text]).suffix(40)) }
                for line in result.pushes ?? [] { post(line) }
                for timer in result.timers ?? [] { _ = Timers.shared.take(timer) }
                if let found = result.reminders, !found.isEmpty {
                    for item in found { await RemindersBridge.shared.add(item) }
                    await RemindersBridge.shared.sync()
                }
                if let note = result.note, !notes.contains(note) {
                    notes.append(note)
                    show(note)
                }
                if problem?.hasPrefix("Can't reach") == true { problem = nil }
            } catch {
                let relayError = error as? RelayError
                piece.tries += 1
                if relayError?.isTemporary == true, piece.tries < 6 {
                    queue[0] = piece
                    problem = relayError?.localizedDescription
                    // While recording, wait and try again; when finishing, do not hold the summary up for long.
                    if phase == .finishing, piece.tries >= 2 { break }
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                } else {
                    try? FileManager.default.removeItem(at: piece.url)
                    queue.removeFirst()
                    problem = relayError?.localizedDescription ?? error.localizedDescription
                }
            }
            waitingUploads = queue.count
        }
        waitingUploads = queue.count
    }

    private func discardQueue() {
        for piece in queue { try? FileManager.default.removeItem(at: piece.url) }
        queue = []
        waitingUploads = 0
    }

    // MARK: notes on the glasses

    /// The glasses mirror phone notifications, so a notification is how a note reaches the lens when the
    /// glasses app is not open.
    private func show(_ note: Note) {
        guard notifyNotes || ambient else { return }
        post(note.text)
    }

    /// A line for the lens by way of a phone notification, which the glasses mirror.
    func post(_ text: String) {
        let content = UNMutableNotificationContent()
        content.body = text
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    // MARK: interruptions (a phone call, Siri)

    private func watchInterruptions() {
        unwatch()
        let center = NotificationCenter.default
        let interruption = center.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { [weak self] notification in
            let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt ?? 0
            Task { @MainActor in self?.interrupted(ended: raw == AVAudioSession.InterruptionType.ended.rawValue) }
        }
        // The audio system restarting, or Lens coming back to the front, are both good moments to try again.
        let reset = center.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main
        ) { [weak self] _ in Task { @MainActor in self?.resume() } }
        let front = center.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in Task { @MainActor in self?.resume() } }
        observers = [interruption, reset, front]
    }

    private func unwatch() {
        for token in observers { NotificationCenter.default.removeObserver(token) }
        observers = []
    }

    private func interrupted(ended: Bool) {
        guard phase == .recording, !(ambient && handedOver) else { return }
        if ended {
            resume()
        } else {
            endPiece()
            startPump()
            pause()
        }
    }
}
