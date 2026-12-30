import Foundation

/// The time as the glasses keep it, and the alarms: by themselves, then against the firmware's own code.
@MainActor func wakeAlarmTests() async {
    let york = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/New_York")!
        return calendar
    }()
    func at(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int, _ second: Int = 0) -> Date {
        york.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: second))!
    }
    // A Tuesday, five past nine in the evening.
    let evening = at(2026, 12, 29, 21, 5)
    let tomorrow = WakeAlarm.day(of: evening, calendar: york) + 1
    func hex(_ data: Data) -> String { data.map { String(format: "%02X", $0) }.joined(separator: " ") }

    await test("the time goes to the glasses as UTC with the zone's difference and when and to what it next changes") {
        // As `system.rs` reads it: utc, ms, -300, the second Sunday of March at 07:00 UTC, -240.
        let data = GlassesTime.message(evening.addingTimeInterval(0.25), zone: york.timeZone)
        let utc = UInt32(evening.timeIntervalSince1970), change = UInt32(at(2027, 3, 14, 3, 0).timeIntervalSince1970)
        let word = { (value: UInt32) in (0..<4).map { String(format: "%02X", value >> (8 * $0) & 0xFF) }.joined(separator: " ") }
        try expect(hex(data) == "01 08 \(word(utc)) FA 00 D4 FE \(word(change)) 10 FF", hex(data))
        // No summer time: nothing changes. A quarter of an hour in the difference stays.
        let nepal = GlassesTime.message(evening, zone: TimeZone(identifier: "Asia/Kathmandu")!)
        try expect(hex(nepal).hasSuffix("00 00 59 01 00 00 00 00 59 01"), hex(nepal))
    }

    await test("an alarm knows when it rings next: once, on days of the week, and over a change of the clocks") {
        var once = WakeAlarm(minute: 420)
        once.setNext(after: evening, calendar: york)
        try expect(once.day == tomorrow && once.next(after: evening, calendar: york) == at(2026, 12, 30, 7, 0), "\(once)")
        try expect(once.next(after: at(2026, 12, 30, 7, 0), calendar: york) == nil && once.last(before: at(2026, 12, 30, 7, 0), calendar: york) == at(2026, 12, 30, 7, 0), "it rings twice")
        try expect(WakeAlarm.day("2026-12-30") == tomorrow && WakeAlarm.day("soon") == nil, "the desktop's day")
        var later = WakeAlarm(minute: 1300)
        later.setNext(after: evening, calendar: york)
        try expect(later.day == tomorrow - 1 && later.when(now: evening, calendar: york) == "Today" && once.when(now: evening, calendar: york) == "Tomorrow", "\(later)")
        let weekdays = WakeAlarm(minute: 390, days: 31)
        try expect(weekdays.next(after: at(2027, 1, 1, 6, 30), calendar: york) == at(2027, 1, 4, 6, 30), "Friday to Monday")
        try expect(weekdays.last(before: at(2027, 1, 3, 12, 0), calendar: york) == at(2027, 1, 1, 6, 30), "back to Friday")
        let sunday = WakeAlarm(minute: 420, days: 64)
        try expect(sunday.next(after: at(2027, 3, 7, 8, 0), calendar: york) == at(2027, 3, 14, 7, 0), "the day summer time begins")
        try expect(WakeAlarm.said(minute: 0) == "12:00 AM" && WakeAlarm.said(minute: 725) == "12:05 PM" && WakeAlarm.said(days: 21) == "Mon, Wed, Fri", "in words")
    }

    await test("the phone plans one notification for each time an alarm comes round") {
        var list = WakeAlarmList()
        var once = WakeAlarm(minute: 420)
        once.setNext(after: evening, calendar: york)
        for alarm in [once, WakeAlarm(minute: 390, days: 65), WakeAlarm(minute: 480, days: 127), WakeAlarm(on: false, minute: 60, days: 127)] {
            try expect(list.put(alarm, now: evening, calendar: york), "no room")
        }
        let rings = list.rings(now: evening, calendar: york)
        try expect(rings.count == 4 && Set(rings.map(\.id)).count == 4, "\(rings.map(\.id))")
        try expect(rings[0].parts.year == 2026 && rings[0].parts.day == 30 && rings[0].parts.hour == 7 && rings[0].parts.minute == 0 && !rings[0].repeats, "\(rings[0])")
        try expect(rings[1].parts.weekday == 2 && rings[2].parts.weekday == 1 && rings[2].repeats, "Monday and Sunday")
        try expect(rings[3].parts == DateComponents(hour: 8, minute: 0) && rings[3].repeats, "every day")
        try expect(!list.put(WakeAlarm(minute: 1), now: evening, calendar: york), "a fifth")
        // The one that rang and will not again makes room, but not while it can still be put off.
        try expect(!list.put(WakeAlarm(minute: 1), now: at(2026, 12, 30, 7, 5), calendar: york), "too soon")
        try expect(list.put(WakeAlarm(minute: 1), now: at(2026, 12, 30, 9, 0), calendar: york) && list.at(0)?.minute == 1 && list.at(1)?.minute == 390, "not its place")
    }

    await test("an alarm asked for by voice is set, switched on again, cancelled, stopped and put off") {
        var list = WakeAlarmList()
        func say(_ json: String, underWay: Bool = false, now: Date? = nil) throws -> WakeAlarmList.Outcome {
            list.take(try JSONDecoder().decode(WakeAlarmSaid.self, from: Data(json.utf8)), underWay: underWay, now: now ?? evening, calendar: york)
        }
        // As `alarmSaid` in shared/prompts/rules.mjs gives them.
        try expect(try say(#"{"minute":420,"days":0,"date":"2026-12-30","label":"gym"}"#) == .changed, "set")
        try expect(list.all.first?.day == tomorrow && list.all.first?.name == "gym", "\(list.all)")
        try expect(try say(#"{"minute":420,"days":0,"date":"2026-12-30","label":""}"#) == .changed && list.all.count == 1 && list.all[0].name == "gym", "the same twice")
        try expect(try say(#"{"minute":390,"days":31,"date":"","label":""}"#) == .changed && list.all.count == 2, "weekdays")
        try expect(try say(#"{"minute":420,"days":0,"date":"2026-12-29","label":""}"#) == .no("That time has just passed."), "in the past")
        try expect(try say(#"{"cancel":true,"all":false,"minutes":[],"label":""}"#) == .no("Which alarm? Say its time."), "one of two")
        try expect(try say(#"{"cancel":true,"all":false,"minutes":[480,1200],"label":""}"#) == .no("No such alarm is set."), "at eight")
        try expect(try say(#"{"cancel":true,"all":false,"minutes":[],"label":"gym"}"#) == .changed && list.all.count == 1, "by name")
        try expect(try say(#"{"cancel":true,"all":false,"minutes":[],"label":""}"#) == .changed && list.all.count == 1 && !list.all[0].on, "the only one, for weekdays: off, not gone")
        try expect(try say(#"{"cancel":true,"all":true,"minutes":[],"label":""}"#) == .no("No alarm is set."), "none")
        try expect(try say(#"{"minute":390,"days":31,"date":"","label":""}"#) == .changed && list.all.count == 1 && list.all[0].on, "on again")
        try expect(try say(#"{"snooze":true}"#) == .no("No alarm is ringing.") && say(#"{"snooze":true}"#, underWay: true) == .snooze, "snooze")
        try expect(try say(#"{"cancel":true,"all":false,"minutes":[],"label":""}"#, underWay: true) == .stop && list.all[0].on, "stop, while it rings")
    }

    // MARK: Against the firmware

    // The stand-in's clock moves only when told to: it is given a time of the test's own choosing.
    let zone = Calendar.current
    let base = zone.date(bySettingHour: 6, minute: 59, second: 50, of: Date())!
    let today = WakeAlarm.day(of: base, calendar: zone)
    /// What the glasses said unasked, in order; each wait goes on behind the last one found.
    @MainActor final class News {
        var said: [WakeAlarmsTold] = [], at = 0
    }
    let heard = News()
    let listening = Task { for await told in session.alarmNews { heard.said.append(told) } }
    defer { listening.cancel() }
    @MainActor func news(_ what: String, until wanted: (WakeAlarmsTold) -> Bool) async throws {
        for _ in 0..<150 {
            while heard.at < heard.said.count {
                heard.at += 1
                if wanted(heard.said[heard.at - 1]) { return }
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw Failed(message: "the glasses did not say: \(what); they said \(heard.said.suffix(3))")
    }

    await test("alarms are kept by the glasses as given, ring by their own clock, are put off by the crown and stopped by a press") {
        try await session.setClock(base)
        await wearer("home")
        var list = WakeAlarmList()
        var seven = WakeAlarm(minute: 420, name: "Up")
        seven.setNext(after: base, calendar: zone)
        try expect(seven.day == today, "not today")
        for alarm in [seven, WakeAlarm(on: false, minute: 60, days: 127)] { _ = list.put(alarm, now: base, calendar: zone) }
        let told = try await session.alarms(.set(list))
        try expect(told.alarms == WakeAlarmsTold.kept(list) && told.clock && !told.underWay && told.missed == nil, "\(told)")
        try expect(try await session.alarms(.state) == told, "asked again")
        await responder.command("T 1000")
        try await shows("the bell on the dashboard") { $0[0].contains(" bell=7:00") }
        await responder.command("T 10000")
        try await shows("it rings") { $0[0].contains(" alarm=ringing") }
        try await news("it rings") { $0.ringing == [0] }
        // The turn of the crown: nine minutes. The same is said to the phone, which then rings again too.
        await responder.command("T 1000")
        await wearer("up")
        try await news("put off") { $0.snoozed == [0] && $0.ringing.isEmpty }
        try await shows("the page is gone") { !$0[0].contains("alarm=ringing") }
        await responder.command("T 541000")
        try await shows("nine minutes later") { $0[0].contains(" alarm=ringing") }
        try await news("it rings again") { $0.ringing == [0] }
        await wearer("press")
        try await news("stopped") { !$0.underWay && $0.missed == nil }
        // Given again at a connection, what has rung does not ring again.
        try expect(!(try await session.alarms(.set(list))).underWay, "it began again")
        await responder.command("T 60000")
        try await shows("quiet, and no bell") { !$0[0].contains("alarm=") && !$0[0].contains("bell=") }
    }

    await test("an alarm is stopped and put off from the phone, and one nobody answers is said to be missed until it is seen") {
        try await session.setClock(base)
        var list = WakeAlarmList()
        _ = list.put(WakeAlarm(minute: 420, days: 127), now: base, calendar: zone)
        _ = try await session.alarms(.set(list))
        await responder.command("T 11000")
        try await news("it rings") { $0.ringing == [0] }
        try expect(try await session.alarms(.snooze).snoozed == [0], "not put off")
        await responder.command("T 541000")
        try await news("it rings again") { $0.ringing == [0] }
        // Stopped on a phone that was away from the glasses: it says so when it meets them.
        let now = base.addingTimeInterval(560)
        let rings = try await session.alarms(.state)
        try expect(list.stoppedHere(rings, stopped: base.addingTimeInterval(30), now: now, calendar: zone), "not taken as stopped")
        try expect(!list.stoppedHere(rings, stopped: base, now: now, calendar: zone) && !list.stoppedHere(rings, stopped: nil, now: now, calendar: zone), "another one's stop")
        try expect(!(try await session.alarms(.stop)).underWay, "not stopped")
        try await shows("the page is gone") { !$0[0].contains("alarm=ringing") }

        // Four rings of a minute, nine minutes between them.
        try await session.setClock(base.addingTimeInterval(86400))
        await responder.command("T \(11_000 + 3 * 600_000 + 61_000)")
        try await news("missed") { $0.missed == 0 && $0.missedMinute == 420 && !$0.underWay }
        await wearer("home")
        try await shows("the dashboard says so") { $0[0].contains(" missed=7:00") }
        try expect(try await session.alarms(.seen).missed == nil, "still missed")
        try await shows("and no more") { !$0[0].contains("missed=") }
        _ = try await session.alarms(.set(WakeAlarmList()))
        try await session.setClock(Date())
    }

    await test("glasses whose firmware has no alarms do not answer, and what is no alarm is left unread") {
        do {
            _ = try await session.alarms(.state, patience: .milliseconds(300), tag: 0x7E)
            throw Failed(message: "tag 0x7E was answered")
        } catch is RNLink.Failure {}
        try expect(WakeAlarmsTold(Data([1, 9, 1, 2])) == nil && WakeAlarmsTold(Data(repeating: 1, count: 34)) == nil, "read")
        // The phone's time told again while connected reaches them too.
        let before = await responder.written.count
        bridge.post(.clock)
        try await quiet()
        try expect(await responder.written.count >= before + 2, "the time was not told")
    }
}
