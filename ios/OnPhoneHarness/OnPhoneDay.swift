import Foundation

/// The rules for reminders and the calendar on the glasses (Lens/OnPhone/Day). EventKit itself is only on the phone.
@MainActor func dayTests() async {
    var parts = DateComponents()
    (parts.year, parts.month, parts.day, parts.hour) = (2026, 7, 15, 10)
    let now = Calendar.current.date(from: parts)!
    func hours(_ count: Double) -> Date { now.addingTimeInterval(count * 3600) }
    let midnight = Calendar.current.startOfDay(for: now)
    func held(_ id: String, _ title: String, _ due: Date? = nil, timed: Bool = true, list: String = "home", repeats: Bool = false, made: Date? = nil) -> HeldReminder {
        HeldReminder(id: id, list: list, title: title, due: due, timed: timed, repeats: repeats, made: made)
    }

    await test("day: reminders with a date come first, the soonest first, then the rest, the oldest first") {
        let book = ReminderBook(open: [
            held("a", "Newer", made: hours(-1)), held("b", "Older", made: hours(-9)), held("c", "Tomorrow", hours(24)), held("d", "Some time today", midnight, timed: false),
            held("e", "Tonight", hours(9)), held("f", "Late", hours(-3)), held("g", "Next month", hours(24 * 30)), held("h", "  "), held("i", "Work", hours(1), list: "work"),
        ])
        try expect(book.shown(in: ["home"], now).map(\.title) == ["Late", "Tonight", "Some time today", "Tomorrow", "Older", "Newer"], "\(book.shown(in: ["home"], now).map(\.title))")
        try expect(book.shown(in: nil, now).count == 7 && book.shown(in: [], now).isEmpty, "the lists")
        var turned = book
        turned.open.reverse()
        try expect(turned.shown(in: nil, now) == book.shown(in: nil, now), "the order depends on what iOS gives first")
    }

    await test("day: no reminder goes to the relay with the to-dos switched off, and only the chosen lists with them on") {
        let book = ReminderBook(open: [held("a", "Tonight", hours(9)), held("b", "Older", made: hours(-9)), held("c", "Work", hours(1), list: "work")])
        for lists in [nil, ["home"], ["work"], []] as [Set<String>?] { try expect(book.forRelay(on: false, in: lists, now).isEmpty, "sent with the switch off") }
        try expect(book.forRelay(on: true, in: ["home"], now).map(\.title) == ["Tonight", "Older"], "a list that was not chosen")
        try expect(book.forRelay(on: true, in: [], now).isEmpty && book.forRelay(on: true, in: nil, now).count == 3, "none chosen, or all")
        let many = ReminderBook(open: (0..<50).map { held("\($0)", "Job \($0)") })
        try expect(many.forRelay(on: true, in: nil, now).count == 30, "too many")
        // The glasses go on getting theirs from the phone, switched as they are.
        try expect(book.shown(in: nil, now).count == 3, "the glasses' own")
    }

    await test("day: when one is due is said in a word, and one due on a day is late only the day after") {
        for (due, timed, words) in [(hours(-0.5), true, "overdue 30m"), (hours(-3), true, "overdue 3h"), (hours(-50), true, "overdue 2d"), (midnight, false, "today"),
                                    (midnight.addingTimeInterval(-86_400), false, "overdue 1d"), (hours(5), true, "3:00 PM"), (hours(24), true, "tmrw"), (hours(48), true, "Fri"), (hours(240), true, "Jul 25")] {
            try expect(DayWords.due(due, timed: timed, now) == words, "\(DayWords.due(due, timed: timed, now)) for \(words)")
        }
        let line = ReminderBook.line([held("a", "Long gone", hours(-30)), held("b", "Call Ann", hours(5))], now)
        try expect(line == "Next: Call Ann \u{B7} 3:00 PM", line)
    }

    await test("day: a reminder is known again by its tag, and one that repeats only for the time it was ticked off") {
        let one = held("a", "Call Ann", hours(1))
        var moved = one
        (moved.title, moved.due) = ("Call Ann Lee", hours(30))
        try expect(ReminderBook.tag(one) == ReminderBook.tag(moved), "changed words lose it")
        let pills = held("p", "Pills", hours(1), repeats: true), next = held("p", "Pills", hours(25), repeats: true)
        try expect(ReminderBook.tag(pills) != ReminderBook.tag(next), "the next time would be ticked off too")
        try expect(ReminderBook(open: [next]).find(tag: ReminderBook.tag(pills)) == nil, "found")
        try expect(ReminderBook(open: [one, next]).find(tag: ReminderBook.tag(one))?.id == "a", "not found")
        try expect(ReminderBook(open: [one, one]).find(tag: ReminderBook.tag(one)) == nil, "guessed between two")
        for index in 0..<5000 { try expect((1...0xFF_FFFF).contains(ReminderBook.tag(of: "id \(index)")), "out of three bytes") }
    }

    await test("day: the same thing is not added twice, and the same words at another time are another thing") {
        let book = ReminderBook(open: [held("a", "Call Ann.", hours(5)), held("b", "Water plants", midnight, timed: false)])
        try expect(book.same(as: "call  ann", due: hours(5))?.id == "a" && book.same(as: "Call Ann", due: nil)?.id == "a", "a double")
        try expect(book.same(as: "Call Ann", due: hours(29)) == nil, "tomorrow's call lost")
        try expect(book.same(as: "Water plants", due: hours(2))?.id == "b" && book.same(as: "Water plants", due: hours(26)) == nil, "by the day")
    }

    await test("day: a list is found again under a new identifier, never guessed at, and missed when it is gone") {
        let home = DayPick.Item(id: "1", name: "Home", account: "iCloud"), work = DayPick.Item(id: "2", name: "Work", account: "iCloud")
        var pick = DayPick(items: [home, work])
        let renewed = DayPick.Item(id: "9", name: "Home", account: "iCloud"), other = DayPick.Item(id: "8", name: "Home", account: "Exchange")
        try expect(pick.found(in: [renewed, other]).ids == ["9"] && pick.found(in: [renewed, other]).missing == ["Work"], "\(pick.found(in: [renewed, other]))")
        try expect(pick.found(in: [renewed, .init(id: "7", name: "Home", account: "iCloud")]).missing == ["Home", "Work"], "guessed")
        pick.set(renewed, false, in: [renewed, work])
        try expect(pick.items == [work], "\(pick.items)")
        pick.set(renewed, true, in: [renewed, work])
        pick.set(renewed, true, in: [renewed, work])
        try expect(pick.items == [work, renewed], "twice")
        let name = "lens-day-\(UUID().uuidString)", defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        try expect(DayPick.read("pick", in: defaults) == nil, "all lists until one was chosen")
        pick.save("pick", in: defaults)
        try expect(DayPick.read("pick", in: defaults) == pick, "not kept")
    }

    await test("day: every way iOS can refuse is said, on the page and on the lens") {
        for thing in [DayAccess.Thing.reminders, .calendar] {
            for access in [DayAccess.addOnly, .refused, .restricted, .notAsked] {
                try expect(access.problem(thing)?.isEmpty == false && access.mark(thing) == "\(thing.rawValue): no access", "\(access)")
                try expect(access.mark(thing).utf8.count <= 31 && DayAccess.old(thing).utf8.count <= 31, "too long for the lens")
            }
            try expect(DayAccess.full.problem(thing) == nil && DayAccess.full.mark(thing).isEmpty, "wrong with nothing wrong")
        }
        try expect(DayAccess.addOnly.problem(.calendar)!.contains("Full Access"), "how to put it right")
    }

    // MARK: With a relay

    func todo(_ title: String, _ at: Double, due: String? = nil) -> RelayTodos.Todo { .init(title: title, due: due, at: hours(at)) }

    await test("day: a relay's to-do goes into Reminders once, and never again after that") {
        var ledger = RelayTodos.Ledger()
        var book = ReminderBook(open: [held("a", "Call Ann")])
        let open = [todo("call ann.", -1), todo("Send the deck", -2, due: "2026-07-16T09:00:00Z")]
        try expect(RelayTodos.plan(open: open, done: [], book: book, completed: [], ledger: &ledger, now) == [.add(open[1])], "one is there already")
        // Added, as DayKeeper does it.
        ledger.note("Send the deck", "b", now)
        book.open.append(held("b", "Send the deck"))
        try expect(RelayTodos.plan(open: open, done: [], book: book, completed: [], ledger: &ledger, now).isEmpty, "a second time")
        // Its words changed in Reminders: still the same one.
        book.open[1].title = "Send the deck to Sam"
        try expect(RelayTodos.plan(open: open, done: [], book: book, completed: [], ledger: &ledger, now).isEmpty, "added again after a change")
        // Deleted there: not made again, and not taken for done.
        book.open.remove(at: 1)
        try expect(RelayTodos.plan(open: open, done: [], book: book, completed: [], ledger: &ledger, now).isEmpty, "brought back")
        // Said again days later, it is new.
        let again = [todo("Send the deck", 50)]
        try expect(RelayTodos.plan(open: again, done: [], book: book, completed: [], ledger: &ledger, hours(51)) == [.add(again[0])], "lost for good")
    }

    await test("day: done in Reminders is ticked off at the relay, and the other way round, without going in circles") {
        var ledger = RelayTodos.Ledger()
        ledger.note("Send the deck", "b", hours(-2))
        let open = [todo("Send the deck", -2)], changed = RelayTodos.Done(id: "b", title: "Send the deck to Sam", at: hours(-1))
        try expect(RelayTodos.plan(open: open, done: [], book: .init(), completed: [changed], ledger: &ledger, now) == [.tickAtRelay("Send the deck")], "by the link")
        // The relay has it among the done now, and that must not end a new one of the same words.
        let book = ReminderBook(open: [held("c", "Send the deck")])
        try expect(RelayTodos.plan(open: [], done: [todo("Send the deck", 0)], book: book, completed: [changed], ledger: &ledger, now).isEmpty, "a new one ended")
        // Completed before the relay heard it again: that one is still to do.
        try expect(RelayTodos.plan(open: [todo("Pay rent", -1)], done: [], book: .init(), completed: [.init(id: "r", title: "Pay rent", at: hours(-20))], ledger: &ledger, now) == [.add(todo("Pay rent", -1))], "last month's")

        ledger.note("Book flights", "d", hours(-5))
        let flights = ReminderBook(open: [held("d", "Book flights to Rome")])
        try expect(RelayTodos.plan(open: [], done: [todo("Book flights", -1)], book: flights, completed: [], ledger: &ledger, now) == [.complete("d")], "ticked off at the relay")
        try expect(RelayTodos.plan(open: [], done: [todo("Book flights", -1)], book: flights, completed: [], ledger: &ledger, now).isEmpty, "a second time, after it was opened again")
        // Both at once: nothing is left to do but to forget it.
        ledger.note("Both", "e", hours(-5))
        try expect(RelayTodos.plan(open: [], done: [todo("Both", -1)], book: .init(), completed: [.init(id: "e", title: "Both", at: hours(-1))], ledger: &ledger, now).isEmpty, "both sides")
        // Ticked off before it was linked: about an earlier one.
        ledger.note("Again", "f", hours(-1))
        try expect(RelayTodos.plan(open: [], done: [todo("Again", -3)], book: .init(open: [held("f", "Again")]), completed: [], ledger: &ledger, now).isEmpty, "an old tick")
    }

    // MARK: The calendar

    func entry(_ title: String, _ start: Double, _ length: Double = 1, allDay: Bool = false, place: String? = nil, off: Bool = false, travel: Int? = nil) -> DayPlan.Entry {
        .init(title: title, start: hours(start), end: hours(start + length), allDay: allDay, place: place, off: off, travelMinutes: travel)
    }
    func whole(_ title: String) -> DayPlan.Entry { .init(title: title, start: midnight, end: midnight.addingTimeInterval(86_399), allDay: true) }

    await test("day: day-long entries do not crowd out the timed ones; what was cancelled, declined or is over is not there") {
        let plan = DayPlan((0..<30).map { whole("Holiday \($0)") } + (0..<30).map { entry("Meeting \($0)", 0.5 + Double($0) / 10) }
            + [entry("Cancelled", 0.1, off: true), entry("Over", -3)], now)
        try expect(plan.entries.count == DayPlan.most && plan.entries.filter(\.allDay).count == DayPlan.mostAllDay, "\(plan.entries.count)")
        try expect(plan.today.count == 6 && plan.today.allSatisfy { !$0.allDay } && plan.today[0].title == "Meeting 0", "\(plan.today.map(\.title))")
        try expect(plan.line == "Next: Meeting 0 \u{B7} 10:30 AM", plan.line)
        try expect(DayPlan([whole("Holiday"), whole("Birthday")], now).line == "All day: Birthday (+1)" && DayPlan([], now).line.isEmpty, "only day-long ones")
    }

    await test("day: the next entry says where it is and when to leave") {
        let plan = DayPlan([entry("Standup", -0.5), entry("Dentist", 1, place: "Dr. Lee, 12 Main St, Portland", travel: 25), entry("Dinner", 30)], now)
        try expect(plan.nextPlace?.place == "Dr. Lee" && plan.nextPlace?.start == hours(1), "\(String(describing: plan.nextPlace))")
        try expect(DayPlan.leave(plan.today[1]) == hours(0.5), "leave")
        try expect(plan.line == "Now: Standup until 10:30 AM", plan.line)
        try expect(DayPlan([entry("Dentist", 1, travel: 25)], now).line == "Leave in 30 min \u{B7} Dentist", "leaving")
        try expect(DayPlan([entry("Dentist", 0.4, travel: 25)], now).line == "Leave now \u{B7} Dentist at 10:24 AM", "late")
        try expect(DayPlan([entry("Dinner", 30)], now).line == "Next: Dinner \u{B7} Thu 4:00 PM" && DayPlan([entry("Dinner", 30, place: "Home")], now).nextPlace == nil, "tomorrow")
        try expect(DayPlan([entry("Call", 1, place: "https://meet.example.com/x")], now).nextPlace == nil && DayPlan.short(" , ") == nil, "a link is no place")
    }
}
