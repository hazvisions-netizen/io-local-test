import Foundation

/// What Lens brings up before it is asked, with no relay: the morning briefing, the evening summary, the nudge and the card before
/// a meeting (relay/server.mjs, "brought up before it is asked for"). When to ask is for `Ahead`, which asks the relay the same.
///
/// The lines are put together here, on the phone. Only one thing is ever sent anywhere: the text of a day, to the wearer's own provider,
/// once in the evening or the next morning, and only with `words` on.
actor PhoneAhead {
    struct Settings: Sendable, Equatable {
        /// What was said may be written up: "Use what was said" in Settings.
        var words = false
        var terms: [String] = []
    }

    struct Parts: Sendable {
        var ai: @Sendable () -> PhoneFirst
        var settings: @Sendable () -> Settings
        var day: @Sendable () async -> PhoneDay
        /// The text of that time.
        var heard: @Sendable (Date, Date) async throws -> [KeptText.Line]
        /// Reminders ticked off in the last month.
        var done: @Sendable () async -> [(title: String, at: Date)] = { [] }
        /// Meetings that were written up, newest first.
        var past: @Sendable () async -> [AheadRules.Past] = { [] }
        var store: DayStore
        var now: @Sendable () -> Date = { Date() }
    }

    /// So many lines more than a day's notes were made from, and they are made again the next morning.
    static let more = 20
    /// Between one look at a day's text and the next, and after a failure.
    private static let pause: TimeInterval = 30 * 60
    /// Fewer words than this are not worth a request.
    private static let least = 200

    private let parts: Parts
    private let rules: BrainRules
    private var writing: [String: Task<DayNotes?, Never>] = [:]
    private var next: [String: Date] = [:]
    /// Days whose text could not be written up when it was last tried.
    private var failed: Set<String> = []

    init(_ parts: Parts, rules: BrainRules = .shared) {
        self.parts = parts
        self.rules = rules
    }

    private func fit(_ lines: [String]) -> [String] { lines.map { AheadRules.fit($0, rules) }.filter { !$0.isEmpty } }

    // MARK: The notes of a day

    /// Whether days are written up at all: switched on, and with an account to do it.
    var writes: Bool { parts.settings().words && parts.ai().account != nil }

    /// A day's notes, made when there are none or when a good deal more was heard since. `again` makes them for any new line.
    func notes(_ day: String, again: Bool = false) async -> DayNotes? {
        let kept = (try? parts.store.now)?.days.first { $0.day == day }
        guard writes, let start = DayNotes.start(day), let end = Calendar.current.date(byAdding: .day, value: 1, to: start) else { return kept }
        if let running = writing[day] { return await running.value ?? kept }
        let now = parts.now()
        guard again || now >= next[day] ?? .distantPast else { return kept }
        let (parts, rules) = (parts, rules)
        failed.remove(day)
        let job = Task { () -> DayNotes? in
            do {
                let lines = try await parts.heard(start, end)
                guard lines.count - (kept?.heard ?? 0) >= (again || kept == nil ? 1 : Self.more), lines.reduce(0, { $0 + $1.text.count }) >= Self.least else { return kept }
                let made = try await DayWriter(ai: parts.ai(), rules: rules, terms: parts.settings().terms).write(day, lines, now: now)
                // Switched off, or the text deleted, while it was being written: not kept.
                guard !Task.isCancelled, parts.settings().words, try await !parts.heard(start, end).isEmpty else { return nil }
                try parts.store.change { kept in
                    kept.days.removeAll { $0.day == day }
                    kept.days.append(made)
                }
                OnPhoneLog.note("day: written up from \(lines.count) lines")
                return made
            } catch {
                OnPhoneLog.note("day: not written up, \((error as? AIError)?.kind.rawValue ?? "failed")")
                self.failed.insert(day)
                return nil
            }
        }
        writing[day] = job
        let made = await job.value
        writing[day] = nil
        next[day] = now + Self.pause
        return made ?? kept
    }

    private func yesterday(_ now: Date) -> String { DayNotes.key(Calendar.current.date(byAdding: .day, value: -1, to: now) ?? now - 86_400) }

    /// Yesterday's notes, for the nudge and the card before a meeting on days without a briefing.
    func keepUp() async { _ = await notes(yesterday(parts.now())) }

    // MARK: What is brought up

    /// The morning's lines, made once a day; empty while there is nothing to say.
    func briefing() async -> DayStore.Made {
        let now = parts.now(), today = DayNotes.key(now), before = yesterday(now)
        if let made = (try? parts.store.now)?.morning, made.day == today { return made }
        let notes = await notes(before)
        let made = DayStore.Made(day: today, lines: fit(AheadRules.morning(await parts.day(), yesterday: notes, done: await parts.done(), settled: settled, now: now)), at: now)
        if !made.lines.isEmpty, !failed.contains(before) { try? parts.store.change { $0.morning = made } }
        return made
    }

    /// The day looked back on. Made once; `again` is the wearer asking for it anew.
    func evening(again: Bool = false) async -> DayStore.Made {
        let now = parts.now(), today = DayNotes.key(now)
        if !again, let made = (try? parts.store.now)?.evening, made.day == today { return made }
        let notes = await notes(today, again: true)
        let made = DayStore.Made(day: today, lines: fit(AheadRules.evening(await parts.day(), today: notes, now: now)), at: now)
        if !made.lines.isEmpty, !failed.contains(today) { try? parts.store.change { $0.evening = made } }
        return made
    }

    /// The last one made, to read again.
    var lastEvening: DayStore.Made? { (try? parts.store.now)?.evening }

    private var settled: [String: AheadRules.Settled] { (try? parts.store.now)?.settled ?? [:] }

    func open(most: Int = 3) async -> [AheadRules.Promise] {
        let now = parts.now()
        let from = DayNotes.key(now - 14 * 86_400), days = ((try? parts.store.now)?.days ?? []).filter { $0.day >= from }
        return AheadRules.open(days, done: await parts.done(), settled: settled, now: now, most: most).map {
            var one = $0
            one.text = AheadRules.fit("Still open: \(one.text)", rules).replacingOccurrences(of: "Still open: ", with: "")
            return one
        }
    }

    /// The wearer's answer to one. Returns the words of it, for ticking off the reminder it was, or nil when it is not open.
    func settle(_ id: String, _ action: AheadRules.Settled.Action) async throws -> String? {
        guard let one = await open(most: .max).first(where: { $0.id == id }) else { return nil }
        let now = parts.now()
        try parts.store.change { kept in
            // Nothing is brought up after a fortnight, so what was answered long ago can go.
            kept.settled = kept.settled.filter { now.timeIntervalSince($0.value.at) < 30 * 86_400 }
            kept.settled[id] = .init(action: action, at: now, text: one.text)
        }
        return one.text
    }

    func before(_ title: String, people: [String], place: String?) async -> [String] {
        fit(AheadRules.before(title, people: people, place: place, days: (try? parts.store.now)?.days ?? [], past: await parts.past()))
    }

    /// For a backup, and out of one.
    func kept() throws -> DayStore.Kept { try parts.store.now }
    func putBack(_ backup: LensBackup) throws { try backup.putDays(in: parts.store) }

    /// Some of the text of these days was deleted. They may be written up again from what is left.
    func forget(_ days: Set<String>) throws {
        for day in days {
            writing[day]?.cancel()
            next[day] = nil
        }
        try parts.store.forget(days)
    }

    func forget() throws {
        for job in writing.values { job.cancel() }
        try parts.store.forget()
    }
}
