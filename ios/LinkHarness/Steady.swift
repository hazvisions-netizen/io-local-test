import Foundation

/// What keeps the phone and the glasses in step all day at little cost.
@MainActor func steadyTests() async {
    await test("the relay is asked often while the glasses are in use, seldom otherwise") {
        let start = ContinuousClock.now
        var pace = RefreshPace()
        try expect(pace.due(start), "nothing was asked yet")
        /// The clock ticks every 15 seconds, as Lens has it; the requests of `minutes`.
        func asked(from: Int, minutes: Int) -> Int {
            var count = 0
            for tick in 1...(minutes * 4) {
                let now = start + .seconds(from * 60 + tick * 15)
                if pace.due(now) {
                    pace.ask(now)
                    count += 1
                }
            }
            return count
        }
        pace.use(start)
        pace.ask(start)
        try expect(asked(from: 0, minutes: 2) == 7, "in use")
        // An hour with the display off: twelve looks, of one request each. It was 240 of three.
        let hour = asked(from: 2, minutes: 60)
        try expect(hour == 12, "\(hour) in an hour at rest")
        let again = start + .seconds(62 * 60 + 1)
        pace.use(again)
        try expect(pace.due(again + .seconds(15)), "in use again")
    }

    await test("a relay that says nothing changed is believed only about what is held from it") {
        func feed(_ json: String) throws -> GlanceFeed { try JSONDecoder().decode(GlanceFeed.self, from: Data(json.utf8)) }
        let memory = GlanceMemory()
        let first = try feed(#"{"weather":"61F Clear","mark":"abc","agentList":[{"pane":"w1:p1","status":"blocked"}],"recentMeetings":[],"told":{"weather":"2026-01-05T10:00:00Z"}}"#)
        try expect(memory.mark(from: "a") == nil && memory.take(first, from: "a")?.weather == "61F Clear", "the first")
        try expect(memory.mark(from: "a") == "abc" && memory.mark(from: "b") == nil, "its mark")
        let same = try feed(#"{"same":true,"mark":"abc"}"#)
        let held = memory.take(same, from: "a")
        try expect(held?.weather == "61F Clear" && held?.agentList?.count == 1 && held?.told?.weather != nil, "what is held")
        try expect(memory.take(same, from: "b") == nil && memory.mark(from: "a") == nil, "another relay's")
        // One from before there was a mark is passed on and not held.
        let old = try feed(#"{"weather":"60F"}"#)
        try expect(memory.take(old, from: "a")?.weather == "60F" && memory.mark(from: "a") == nil, "an older relay")
    }

    await test("the glasses are told of the phone's battery and clock again when they have moved") {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let told = PhoneState.Told(state: .init(battery: 60, charging: false), at: start, clock: start, offset: -28_800)
        let soon = start.addingTimeInterval(600)
        try expect(!told.wantsState(.init(battery: 57, charging: false), at: soon) && told.wantsState(.init(battery: 55, charging: false), at: soon), "by five")
        try expect(told.wantsState(.init(battery: 60, charging: true), at: soon), "charging began")
        try expect(told.wantsState(.init(battery: 60, charging: false), at: start.addingTimeInterval(1800)), "half an hour")
        try expect(!told.wantsClock(at: soon, offset: -28_800) && told.wantsClock(at: soon, offset: -25_200), "another time zone")
        try expect(told.wantsClock(at: start.addingTimeInterval(3600), offset: -28_800), "an hour")
    }

    await test("whoever waits for sound from the glasses is woken by the link, by its end and by time, and never left") {
        let link = Quiet()
        let session = GlassesSession(transport: link, phone: Data(count: 6), timeout: .milliseconds(50))
        // Signing in fails, for nothing answers; it starts the reading.
        _ = try? await session.signIn()
        func waited(_ time: Duration, _ meanwhile: @escaping @Sendable () async -> Void) async -> Duration {
            let start = ContinuousClock.now
            let helper = Task {
                try? await Task.sleep(for: .milliseconds(60))
                await meanwhile()
            }
            await session.audioWait(time)
            await helper.value
            return ContinuousClock.now - start
        }
        let slept = await waited(.milliseconds(150)) {}
        try expect(slept >= .milliseconds(145) && slept < .seconds(1), "by time: \(slept)")
        let woken = await waited(.seconds(20)) { link.say(RNLink.frame(sequence: 9, business: .diagnostics, payload: RNLink.envelope(kind: 34, json: "{}"))) }
        try expect(woken < .seconds(5), "by a word from the glasses: \(woken)")
        try expect(await waited(.seconds(20)) {} < .seconds(5), "at once, while that is not taken up")
        try expect(await session.audioNudged(), "the word")
        let waiter = Task { await session.audioWait(.seconds(20)) }
        try await Task.sleep(for: .milliseconds(50))
        waiter.cancel()
        let start = ContinuousClock.now
        await waiter.value
        try expect(ContinuousClock.now - start < .seconds(5), "called off")
        try expect(await waited(.seconds(20)) { link.end() } < .seconds(5), "the link ended")
        try expect(await waited(.seconds(20)) {} < .seconds(5), "a link that has ended is not waited for")
    }
}

/// A link on which nothing is said but what a test says.
private final class Quiet: LinkTransport, @unchecked Sendable {
    private let made = AsyncStream.makeStream(of: Data.self)
    func pairingInfo() async throws -> Data { Data(count: 20) }
    func send(_ data: Data) async throws {}
    func notifications() -> AsyncStream<Data> { made.stream }
    func say(_ data: Data) { made.continuation.yield(data) }
    func end() { made.continuation.finish() }
}
