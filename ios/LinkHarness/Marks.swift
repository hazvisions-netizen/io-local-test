import Foundation

private func action(_ at: Int?, _ age: Int?) -> GlassesWire.Action { .init(kind: .mark, index: 0, rev: 0, arg: 0, at: at, age: age) }

/// What the glasses say after two taps: how many marks wait on them, and the words that come up.
@MainActor private func tapTwice() async -> [String] {
    await responder.command("I mark").first { $0.hasPrefix("M ") }?.split(separator: " ", maxSplits: 2).map(String.init) ?? []
}
@MainActor private func arrived(_ count: Int) async throws -> [(id: String, at: Date)] {
    for _ in 0..<150 {
        let marks = await desktop.marks
        if marks.count >= count { return marks }
        try await Task.sleep(for: .milliseconds(20))
    }
    throw Failed(message: "\(await desktop.marks.count) marks arrived, expected \(count)")
}
/// How many times the glasses were told that one is safe.
@MainActor private func told() async -> Int { await responder.written.filter { $0.range(of: Data("\"marked\"".utf8)) != nil }.count }

/// Moments marked on the glasses, from two taps on the temple to being safe on the phone.
@MainActor func markTests() async {
    await test("the time of a marked moment comes from the glasses' clock where the age agrees, and from the age where not") {
        let paris = Calendar.gregorian("Europe/Paris"), utc = Calendar.gregorian("UTC")
        // On the glasses 14:32:10 on 1 July: summer time, half a year of days that are not all 24 hours after 1 January.
        let when = paris.date(from: DateComponents(year: 2026, month: 7, day: 1, hour: 14, minute: 32, second: 10))!
        let days = utc.dateComponents([.day], from: utc.date(from: DateComponents(year: 2020, month: 1, day: 1))!,
                                               to: utc.date(from: DateComponents(year: 2026, month: 7, day: 1))!).day!
        let at = days * 86_400 + 14 * 3600 + 32 * 60 + 10
        func made(_ at: Int, _ age: Int?, _ received: Date) -> Date { GlassesMark(action(at, age))!.made(received: received, calendar: paris) }
        try expect(made(at, 0, when + 0.4) == when, "at once")
        try expect(made(at, 7201, when + 7203) == when, "told two hours later, a second out")
        try expect(made(at, nil, when + 90_000) == when, "a day later, after they were off")
        // The clock was an hour out, as after a flight: the age is right.
        try expect(made(at - 3600, 60, when + 60) == when, "another time zone")
        // A clock that was never set, or runs ahead, says nothing.
        try expect(made(35, 60, when + 60) == when && made(35, nil, when) == when && made(at + 7200, nil, when) == when, "no believable clock")
        try expect(made(at + 2, 0, when) == when, "never in the future")
        try expect(GlassesMark(action(nil, 3)) == nil && GlassesMark(.init(kind: .pause, index: 0, rev: 0, arg: 0, at: at)) == nil, "not a mark")
    }

    await test("two taps on the temple mark the moment; the glasses keep it until this phone has it on its disk") {
        await wearer("open")
        try await quiet()
        await desktop.setMarksFail(true)
        let said = await tapTwice()
        try expect(said.count == 3 && said[1] == "1" && said[2].contains("Marked "), "the glasses say \(said)")
        try await quiet()
        try expect(await desktop.marks.isEmpty, "kept though the disk was full")
        try expect(await told() == 0, "the glasses were told it is safe when it was not")

        // The next one brings the first along, one after the other.
        await desktop.setMarksFail(false)
        try await Task.sleep(for: .milliseconds(1200))
        let second = await tapTwice()
        try expect(second.count == 3 && second[1] == "2", "the first one is not kept on the glasses: \(second)")
        let marks = try await arrived(2)
        try await quiet()
        try expect(marks.count == 2 && marks[0].id != marks[1].id && marks[0].id.hasPrefix("glasses-"), "\(marks)")
        try expect(await told() == 2, "told \(await told()) times")
        for mark in marks { try expect(abs(mark.at.timeIntervalSinceNow) < 120, "made at \(mark.at)") }
    }
}

private extension Calendar {
    static func gregorian(_ zone: String) -> Calendar {
        var made = Calendar(identifier: .gregorian)
        made.timeZone = TimeZone(identifier: zone)!
        return made
    }
}
