import Foundation

/// The phone's own to-dos and calendar on the glasses, with a relay that may be away: ticks here and there, and what cannot be
/// relied on. EventKit is a stand-in that keeps what it was told.
private actor FakePhone: GlassesBackend {
    var book = ReminderBook()
    var stale = ("", "")
    var agenda: [GlanceFeed.Entry] = []
    var place: DayLists.Place?
    var on = true
    var relay: [GlanceFeed.Todo]?
    var refuses = false
    /// How long completing one takes, and how often each was completed.
    var slow = Duration.zero
    var completed: [String] = []

    func set(_ change: @Sendable (isolated FakePhone) -> Void) { change(self) }

    func glance() async throws -> GlanceFeed {
        guard let relay else { throw RNLink.Failure("down") }
        return GlanceFeed(todos: relay, todoCount: relay.count)
    }
    func agents() async throws -> [AgentInfo] { [] }
    func recent() async throws -> [RecentMeeting] { [] }
    func todoDone(title: String) async throws {
        completed.append("relay:" + title)
        relay?.removeAll { $0.title == title }
    }
    func todoDone(_ todo: GlanceFeed.Todo) async throws {
        guard let id = todo.reminder else { return try await todoDone(title: todo.title) }
        if refuses { throw RNLink.Failure("no access") }
        try? await Task.sleep(for: slow)
        guard book.open.contains(where: { $0.id == id }) else { return }
        completed.append(id)
        book.open.removeAll { $0.id == id }
    }
    func todoLate(tag: UInt32, known: GlanceFeed.Todo?) async throws {
        if let known { try await todoDone(known) } else if let one = book.find(tag: tag) { try await todoDone(.init(title: one.title, due: nil, reminder: one.id)) }
    }
    func lists() async -> DayLists? {
        guard on else { return nil }
        let now = Date()
        let shown = book.shown(in: nil, now)
        var made = DayLists()
        made.todos = shown.map { .init(title: $0.title, due: "", dueShort: $0.due.map { DayWords.due($0, now) }, reminder: $0.id, tag: ReminderBook.tag($0)) }
        made.todoCount = shown.count
        made.nextReminder = ReminderBook.line(shown, now)
        made.agenda = agenda
        made.nextEvent = ""
        made.place = place
        (made.staleCalendar, made.staleTodos) = stale
        return made
    }
    func agentSummary(pane: String) async throws -> AgentSummary { throw RNLink.Failure("none") }
    func agentAnswer(pane: String, choice: String, mark: String) async throws {}
    func agentOutput(pane: String) async throws -> String { "" }
    func agentPrompt(pane: String, text: String) async throws {}
    func ask(_ question: String) async throws -> String { "" }
    func mark(id: String, at: Date) async throws {}
}

@MainActor func dayListTests() async {
    let desk = FakePhone()
    // A connection is a transport, a session and a bridge of its own, as in the app: what one of them had begun to read ends
    // with it. The one before must be over, as both speak to the same stand-in.
    var line = Responder(), link: GlassesSession?, bridge: GlassesBridge!, running: Task<Void, any Error>?
    func hangUp() async {
        running?.cancel()
        _ = await running?.result
        await link?.close()
    }
    func connect() {
        line = Responder()
        let session = GlassesSession(transport: line, phone: phone, timeout: .seconds(5))
        let made = GlassesBridge(session: session, backend: desk, voice: microphone)
        (link, bridge, running) = (session, made, Task { try await made.run() })
    }
    func wearer(_ inputs: String...) async { for input in inputs { await line.command("I " + input) } }
    /// The sensors task's turn, over and over: that is where the glasses tell of a tick they kept.
    func pass() async throws {
        for _ in 0..<20 {
            await line.command("T 100")
            try await Task.sleep(for: .milliseconds(50))
        }
    }
    func shows(_ what: String, _ wanted: ([String]) -> Bool) async throws {
        var last: [String] = []
        for _ in 0..<200 {
            last = await line.screen()
            if wanted(last) { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw Failed(message: "\(what): the lens shows \(last)")
    }
    // The bridge of the tests before is stopped, and what they left on the lens has gone.
    await session.close()
    for command in ["C 1", "I wake", "T 12000", "I open"] { await line.command(command) }
    connect()
    func rows(_ what: String, _ wanted: [String]) async throws {
        try await shows(what) { screen in screen[0].hasPrefix("Dashboard Todos") && screen.dropFirst(2).filter { $0.hasPrefix("> ") || $0.hasPrefix("  ") }.map { String($0.dropFirst(2)) } == wanted }
    }
    func completed(_ wanted: [String]) async throws {
        for _ in 0..<150 {
            if await desk.completed == wanted { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw Failed(message: "completed \(await desk.completed), expected \(wanted)")
    }
    let ids = ["a", "b", "c", "d"]
    func fill() async {
        await desk.set { phone in
            phone.book.open = zip(ids, ["Send the deck", "Call Sam", "Book flights", "Pay rent"]).enumerated().map { at, one in
                HeldReminder(id: one.0, title: one.1, due: nil, made: Date(timeIntervalSince1970: Double(at)))
            }
            phone.completed = []
        }
    }

    await test("the phone's own to-dos and calendar show with the relay away") {
        await fill()
        let start = Date().addingTimeInterval(1500), stamp = ISO8601DateFormatter()
        let sameDay = Calendar.current.isDateInToday(start)
        let entry = GlanceFeed.Entry(title: "Dentist", start: stamp.string(from: start), end: stamp.string(from: start + 1800), leaveBy: nil)
        await desk.set { phone in
            phone.agenda = [entry]
            phone.place = .init(start: start, name: "Room 4")
        }
        bridge.post(.fetch)
        await wearer("todos")
        try await rows("the reminders", ["Send the deck", "Call Sam", "Book flights", "Pay rent"])
        let parts = Calendar.current.dateComponents([.hour, .minute], from: start)
        try await shows("where the next event is") { $0[0].contains(" where=\(parts.hour! * 60 + parts.minute!) Room 4") }
        // Just before midnight there is no later today to show.
        if sameDay { try await shows("what is next") { $0[0].contains("|Dentist|") } }
        // They are as new as this look at them, and are not marked as old for the relay's silence. The weather is the relay's.
        for _ in 0..<150 where await !line.written.contains(where: { $0.range(of: Data("\"fresh\"".utf8)) != nil }) { try await Task.sleep(for: .milliseconds(20)) }
        let told = await line.written.filter { $0.range(of: Data("\"fresh\"".utf8)) != nil }
        try expect(told.count == 1 && told[0].range(of: Data("- 0 0 - 0".utf8)) != nil, "told \(told.count) times")
    }

    await test("a tick completes the reminder at once, and a slow answer does not put the row back") {
        await desk.set { $0.slow = .milliseconds(400) }
        await wearer("todos", "press")
        // Asked again while it is being completed, the phone still has it.
        bridge.post(.fetch)
        try await rows("gone at once", ["Call Sam", "Book flights", "Pay rent"])
        try await Task.sleep(for: .milliseconds(150))
        try await rows("and not back", ["Call Sam", "Book flights", "Pay rent"])
        try await completed(["a"])
        await desk.set { $0.slow = .zero }
        // Completed or added on another device: the glasses follow.
        await desk.set { phone in
            phone.book.open.removeAll { $0.id == "b" }
            phone.book.open.append(HeldReminder(id: "e", title: "Water plants", due: nil, made: .distantPast))
        }
        bridge.post(.fetch)
        try await rows("changed elsewhere", ["Water plants", "Book flights", "Pay rent"])
    }

    await test("a tick that cannot be done puts the row back and says so") {
        await desk.set { $0.refuses = true }
        await wearer("todos", "press")
        try await rows("back again", ["Water plants", "Book flights", "Pay rent"])
        await desk.set { $0.refuses = false }
    }

    await test("ticks made without the phone are kept, and done one after the other when it is back") {
        await fill()
        bridge.post(.fetch)
        await wearer("todos")
        try await rows("four", ["Send the deck", "Call Sam", "Book flights", "Pay rent"])
        await hangUp()
        await line.command("C 0")
        await wearer("press", "down", "press")
        try await rows("two ticked off here", ["Call Sam", "Pay rent"])
        // Meanwhile one of them was completed on the phone, and another was put in front.
        await desk.set { phone in
            phone.book.open.removeAll { $0.id == "a" }
            phone.book.open.insert(HeldReminder(id: "z", title: "First", due: nil, made: .distantPast), at: 0)
        }
        await line.command("C 1")
        connect()
        try await pass()
        try await completed(["c"])
        await wearer("todos")
        try await rows("in step again", ["First", "Call Sam", "Pay rent"])
        try await pass()
        try await completed(["c"])
    }

    await test("a tick lost on its way with the link is told again, and is done once") {
        await desk.set { $0.completed = [] }
        await wearer("todos")
        await hangUp()
        // The glasses still think that the phone hears them.
        await wearer("press")
        await line.command("C 0")
        await line.command("C 1")
        connect()
        try await pass()
        try await completed(["z"])
        try await rows("one less", ["Call Sam", "Pay rent"])
    }

    await test("no access is said on the glasses, and is not an empty list") {
        await desk.set { phone in
            phone.book.open = []
            phone.agenda = []
            phone.place = nil
            phone.stale = (DayAccess.refused.mark(.calendar), DayAccess.addOnly.mark(.reminders))
        }
        bridge.post(.fetch)
        await wearer("todos")
        try await shows("on the page") { screen in screen.dropFirst().contains { $0.contains("Reminders: no access") } && !screen.contains { $0.contains("Nothing to do") } }
        try await shows("for the resting dashboard, whose tests are the firmware's") { $0[0].contains(" stale=Calendar: no access|Reminders: no access") }
        await desk.set { $0.stale = ("", "") }
        bridge.post(.fetch)
        try await shows("and gone") { !$0[0].contains("no access") }
    }

    await test("with Reminders not switched on the relay's list is as it was, and its ticks are kept as well") {
        await desk.set { phone in
            phone.on = false
            phone.completed = []
            phone.relay = [.init(title: "From the relay", due: ""), .init(title: "Another", due: "")]
        }
        bridge.post(.fetch)
        await wearer("todos")
        try await rows("the relay's", ["From the relay", "Another"])
        await hangUp()
        await line.command("C 0")
        await wearer("press")
        await line.command("C 1")
        connect()
        try await pass()
        try await completed(["relay:From the relay"])
        try await rows("one left", ["Another"])
    }
    await hangUp()

    await test("a list asked for before a tick was dealt with is the only one it is taken out of") {
        var struck = StruckTodos()
        let list = [GlanceFeed.Todo(title: "A", due: nil, tag: 1), GlanceFeed.Todo(title: "B", due: nil, tag: 2)]
        struck.strike(1)
        try expect(struck.strip(list, asked: 4).map(\.title) == ["B"], "while it is dealt with")
        struck.dealtWith(1, asked: 4)
        try expect(struck.strip(list, asked: 4).map(\.title) == ["B"], "asked for before")
        try expect(struck.strip(list, asked: 5).count == 2, "opened again on the phone: it stays away")
        struck.strike(2)
        struck.failed(2)
        try expect(struck.strip(list, asked: 5).count == 2, "failed")
    }
}
