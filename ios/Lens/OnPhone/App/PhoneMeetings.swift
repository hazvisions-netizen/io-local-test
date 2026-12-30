import Foundation
import Observation
import UIKit

/// Meetings with no relay, joined to the rest of the app: `MeetingRecorder` starts and stops them, the glasses' sound is written down
/// here, and `MeetingKeeper` makes text and a write-up of it. All of it stays on this iPhone, but for the text that goes to the
/// provider of the wearer's own key when a meeting is over.
@MainActor
@Observable
final class PhoneMeetings {
    static let shared = PhoneMeetings()

    /// The newest first.
    private(set) var list: [KeptMeeting] = []
    /// The meeting being recorded.
    private(set) var recording: String?
    /// The meeting being written up.
    private(set) var writing: String?
    /// Why nothing can be kept, or no sound can be turned into text.
    private(set) var problem: String?

    @ObservationIgnored private var store: KeptMeetings?
    @ObservationIgnored private var keeper: MeetingKeeper?
    @ObservationIgnored private var tape: MeetingTape?
    @ObservationIgnored private var ticking: Task<Void, Never>?
    @ObservationIgnored private var working: Task<Void, Never>?
    @ObservationIgnored private var grace = UIBackgroundTaskIdentifier.invalid

    /// Lens was closed in a meeting: up to this long after the last word it goes on, and after that it is over.
    static let goesOn = 3.0 * 3600

    private init() {
        for name in [UIApplication.didBecomeActiveNotification, UIApplication.protectedDataDidBecomeAvailableNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in MainActor.assumeIsolated { PhoneMeetings.shared.work(fresh: true) } }
        }
    }

    /// Tried again each time: before the first unlock after a restart it cannot be opened.
    private func opened() throws -> (KeptMeetings, MeetingKeeper) {
        if let store, let keeper { return (store, keeper) }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
        do {
            let store = try KeptMeetings(folder: base.appendingPathComponent("meetings", isDirectory: true)), keeper = make(store)
            (self.store, self.keeper, list) = (store, keeper, store.list)
            return (store, keeper)
        } catch {
            problem = KeptMeetings.broken.words
            throw KeptMeetings.broken
        }
    }

    private func make(_ store: KeptMeetings) -> MeetingKeeper {
        let brain = PhoneBrain.shared, setup = brain.setup
        let terms: @Sendable () -> [String] = { setup.kept.terms ?? [] }
        let apple: @Sendable () -> MeetingWriter? = { setup.phone.flatMap { $0.missing == nil ? .apple($0, terms: terms()) : nil } }
        return MeetingKeeper(.init(
            recogniser: { try await PhoneBrain.recogniser($0) },
            settings: { setup.mind(phrase: AssistantName.typedPhrase()) },
            live: brain.live,
            locked: { await MainActor.run { !UIApplication.shared.isProtectedDataAvailable } },
            // With a key the account and nothing else: a poorer write-up in its place would not be told from a good one.
            writer: { setup.usesAccount ? .account(setup.client(setup.kept.ai), ownServer: setup.kept.ai.provider == .compatible, terms: terms()) : apple() },
            apple: apple,
            more: { await MainActor.run { KeptRunner.shared.state.amount.seconds > 0 && KeptRunner.shared.state.held != .listeningOff } },
            told: { await PhoneMeetings.shared.look() },
            heard: { id, lines in await MainActor.run { if PhoneMeetings.shared.recording == id { MeetingRecorder.shared.heardHere(lines) } } },
            written: { await PhoneMeetings.shared.written($0) }), store: store)
    }

    private func look() async {
        guard let store, let keeper else { return }
        list = store.list
        writing = await keeper.writing
        problem = await keeper.held
    }

    // MARK: Recording

    func start(_ title: String) throws -> KeptMeeting {
        let (store, _) = try opened()
        let now = Date()
        let form = DateFormatter()
        form.locale = Locale(identifier: "en_US_POSIX")
        form.dateFormat = "yyyyMMdd-HHmmss"
        let meeting = KeptMeeting(id: "\(form.string(from: now))-\(UUID().uuidString.prefix(4).lowercased())", title: title.isEmpty ? "Meeting" : title, started: now)
        try store.begin(meeting)
        take(meeting, store)
        return meeting
    }

    private func take(_ meeting: KeptMeeting, _ store: KeptMeetings) {
        recording = meeting.id
        tape = MeetingTape(store, meeting.id)
        list = store.list
        ticking = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }
                self?.note { try $0.tick(Date()) }
            }
        }
    }

    func sound(_ chunk: [Int16], own: [UInt8]?) { note { try $0.sound(chunk, own: own, now: Date()) } }
    func quiet(_ count: Int) { note { try $0.quiet(count) } }

    private func note(_ act: (MeetingTape) throws -> Bool) {
        guard let tape else { return }
        do { if try act(tape) { work() } } catch { problem = error.localizedDescription }
    }

    /// The meeting is over. The rest of its sound becomes text, and then it is written up.
    func stop() {
        guard let id = recording else { return }
        note { try $0.end() }
        ticking?.cancel()
        (ticking, tape, recording) = (nil, nil, nil)
        end(id, Date())
        work()
    }

    private func end(_ id: String, _ at: Date) {
        do { _ = try store?.change(id) { $0.ended = max(at, $0.started) } } catch { problem = error.localizedDescription }
        list = store?.list ?? []
    }

    /// As Lens starts: a meeting it was closed in goes on, or is over when that was long ago, and what waits is done.
    func resume() {
        guard BrainMode.isPhone, recording == nil, let (store, _) = try? opened() else { return }
        let now = Date()
        for meeting in store.list where meeting.ended == nil {
            let last = max(meeting.lines.last?.at ?? meeting.started, store.waiting(meeting.id).last.flatMap { store.sound(meeting.id, $0) }.map { $0.began + $0.seconds } ?? meeting.started)
            if recording == nil, now.timeIntervalSince(last) < Self.goesOn, MeetingRecorder.shared.takeUp(meeting) {
                take(meeting, store)
                LinkJournal.note("the meeting Lens was closed in goes on")
            } else {
                end(meeting.id, last)
            }
        }
        takeLate()
        work()
    }

    // MARK: Text and write-up

    func work(fresh: Bool = false) {
        guard BrainMode.isPhone, let (store, keeper) = try? opened() else { return }
        guard store.list.contains(where: { $0.needsWriting || !store.waiting($0.id).isEmpty }) else { return }
        // Without the screen on, iOS gives Lens only moments: a little longer is asked for.
        if grace == .invalid { grace = UIApplication.shared.beginBackgroundTask(withName: "Meeting") { MainActor.assumeIsolated { PhoneMeetings.shared.letGo() } } }
        guard working == nil else {
            // It is told that there is more.
            Task {
                if fresh { await keeper.freshStart() }
                await keeper.work()
            }
            return
        }
        working = Task {
            if fresh { await keeper.freshStart() }
            await keeper.work()
            working = nil
            letGo()
        }
    }

    private func letGo() {
        guard grace != .invalid else { return }
        UIApplication.shared.endBackgroundTask(grace)
        grace = .invalid
    }

    func writeNow(_ id: String, apple: Bool) {
        guard let (_, keeper) = try? opened() else { return }
        Task { await keeper.writeNow(id, apple: apple) }
    }

    private func written(_ id: String) async {
        guard let store, let meeting = store[id] else { return }
        list = store.list
        // As the relay does: what the wearer took on goes to Reminders, once. Apple's model is wrong about that too often: there the wearer adds them.
        if meeting.by == .account, meeting.reminded != true {
            _ = try? store.change(id) { $0.reminded = true }
            for (at, job) in (meeting.writeUp?.tasks ?? []).enumerated() where job.yours { await remind(id, at) }
        }
        await DashboardFeed.shared.send(force: true)
    }

    /// Adds a task to Apple Reminders. False when that is not allowed.
    @discardableResult
    func remind(_ id: String, _ at: Int) async -> Bool {
        guard let store, let job = store[id]?.writeUp?.tasks[safe: at], job.reminded != true else { return true }
        let due = job.date.flatMap { $0 > Date() ? ISO8601DateFormatter().string(from: $0) : nil }
        // A day that could not be made out stays in the words.
        let title = due == nil && !job.due.isEmpty ? "\(job.task) (\(job.due))" : job.task
        guard await RemindersBridge.shared.add(.init(title: title, due: due)) else { return false }
        _ = try? store.change(id) { if $0.writeUp?.tasks[safe: at]?.task == job.task { $0.writeUp?.tasks[at].reminded = true } }
        DayKeeper.shared.changed()
        list = store.list
        return true
    }

    // MARK: Sound the glasses kept while the phone was away

    /// There is a meeting such sound may belong to, so it is wanted with all-day listening off as well.
    var wantsKept: Bool { recording != nil || list.contains { $0.ended.map { $0 > Date() - 86_400 } ?? false } }

    /// A pause of listening does not stop a meeting.
    func covers(_ from: Date, _ to: Date) -> Bool { list.contains { $0.started < to && ($0.ended ?? .distantFuture) > from } }

    func takeLate() {
        guard let store, let text = try? KeptRunner.shared.text() else { return }
        for one in store.list where one.started > Date() - 14 * 86_400 {
            let late = ((try? text.lines(from: one.started, to: one.ended ?? Date(), media: true)) ?? []).filter(\.late)
            func those(_ media: Bool) -> [KeptMeeting.Line] { late.filter { $0.mark.isMedia == media }.map { .init(at: $0.at, text: $0.text, late: true) } }
            if !late.isEmpty { try? store.late(one.id, those(false), media: those(true), now: Date()) }
        }
        if store.list != list { list = store.list }
        work()
    }

    // MARK: For the pages and the glasses

    /// Looks what there is, for a page that opens.
    func open() { if let (store, _) = try? opened(), store.list != list { list = store.list } }

    func delete(_ id: String) {
        guard id != recording else { return }
        do { try opened().0.delete(id) } catch { problem = KeptMeetings.broken.words }
        list = store?.list ?? []
    }

    func deleteAll() { for one in list { delete(one.id) } }

    /// For the card before the next meeting.
    func past() -> [AheadRules.Past] {
        open()
        return list.compactMap(\.past)
    }

    /// What the glasses' dashboard says of meetings, as the relay's /api/glance has it.
    func glance() -> [String: JSONValue] {
        open()
        var made: [String: JSONValue] = [
            "meetingsToday": .int(list.count { $0.written != nil && $0.writeUp != nil && Calendar.current.isDateInToday($0.started) }),
        ]
        if let now = list.first(where: { $0.id == recording }) {
            (made["recording"], made["ambient"], made["title"], made["started"]) = (true, false, .string(now.title), .string(PhoneMind.stamp(now.started)))
        }
        if let last = list.first(where: { $0.writeUp?.isEmpty == false }), let write = last.writeUp, let written = last.written {
            (made["recentTitle"], made["recentAt"]) = (.string(last.title), .string(PhoneMind.stamp(written)))
            made["recentSummary"] = .string(String((BrainRules.shared("meetingShort", write.json)["summary"]?.string ?? "").prefix(220)))
        }
        return made
    }

    /// The glasses' page of meetings, as the relay's /api/recent has it.
    func recent() -> [RecentMeeting] {
        open()
        return list.filter { $0.writeUp?.isEmpty == false }.prefix(8).map { one in
            let short = BrainRules.shared("meetingShort", one.writeUp?.json ?? .null)
            return RecentMeeting(title: one.title, when: one.started.formatted(.dateTime.weekday(.abbreviated).hour().minute()),
                                 summary: short["summary"]?.string, actions: short["actions"]?.string)
        }
    }
}

extension Array {
    subscript(safe at: Int) -> Element? { indices.contains(at) ? self[at] : nil }
}

extension KeptMeeting {
    /// As the pages for the relay's meetings take it.
    var shown: Meeting {
        Meeting(id: id, title: title, started: PhoneMind.stamp(started), ended: ended.map(PhoneMind.stamp),
                segments: lines.enumerated().map { Segment(seq: $0.offset, at: PhoneMind.stamp($0.element.at), text: $0.element.text, speaker: $0.element.mine ? "You" : nil) },
                notes: [], summary: summary, writeUp: writeUp)
    }
}
