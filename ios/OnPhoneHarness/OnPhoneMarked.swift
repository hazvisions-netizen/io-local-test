import Foundation

/// Marked moments with Lens on this phone alone: the list on the disk, and what was being said at each.
func markedTests() async {
    let noon = Calendar.current.date(from: DateComponents(year: 2026, month: 3, day: 12, hour: 12))!
    func place() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("marked-\(UUID().uuidString)", isDirectory: true) }

    await test("marked: kept over a restart, told twice it is one, and what waits for a relay is apart") {
        let folder = place()
        defer { try? FileManager.default.removeItem(at: folder) }
        let marks = MarkedMoments(folder: folder)
        try expect(try marks.span() == nil && marks.waiting.isEmpty, "not empty")
        try marks.add(.init(id: "glasses-2", at: noon + 60))
        try marks.add(.init(id: "glasses-1", at: noon))
        // The same id, and the same two taps under another one.
        try same(try marks.add(.init(id: "glasses-1", at: noon + 40)).at, noon)
        try same(try marks.add(.init(id: "other", at: noon + 1)).id, "glasses-1")
        // A spoken one so close is one of its own.
        try marks.add(.init(id: "said", at: noon + 1, from: "voice", note: "The blue one"))
        try marks.add(.init(id: "glasses-3", at: noon + 90, waits: true))

        let again = MarkedMoments(folder: folder)
        let found = try again.between(noon, noon + 3600, text: nil)
        try same(found.map(\.id), ["glasses-1", "said", "glasses-2"])
        try same(found.map(\.clock), ["12:00", "12:00", "12:01"])
        try same(found[1].line, "12:00 \u{b7} The blue one")
        try same(again.waiting.map(\.id), ["glasses-3"])
        try same(try again.span(), noon...(noon + 60))
        try again.remove("glasses-2")
        try same(try again.between(noon, noon + 3600, text: nil).count, 2)
        // Deleting the phone's own leaves what is on its way to the relay.
        try again.removeAll()
        try expect(try MarkedMoments(folder: folder).span() == nil && again.waiting.count == 1, "not all, or too much")
    }

    await test("marked: the moment is the two minutes before it, and a mark with no text has its time") {
        let folder = place()
        defer { try? FileManager.default.removeItem(at: folder) }
        let marks = MarkedMoments(folder: folder), text = try KeptText(folder: folder)
        for (at, words) in [(-121.0, "Too early."), (-100, "We could take the blue one."), (-4, "It is forty. Hey Claude, mark that."), (-1, "Hey Claude, mark that."), (30, "Too late.")] {
            try text.add(.init(at: noon + at, text: words))
        }
        try marks.add(.init(id: "a", at: noon))
        try marks.add(.init(id: "b", at: noon + 1800))
        let found = try marks.between(noon, noon + 3600, text: text)
        try same(found[0].passage?.map(\.text), ["We could take the blue one.", "It is forty."])
        try same(found[0].line, "12:00 \u{b7} \u{201C}We could take the blue one. It is forty.\u{201D}")
        try same(found[1].line, "12:30")
        // Text that comes late, from the glasses' own storage, finds its mark.
        try text.add(.init(at: noon + 1750, text: "Heard while the phone was away.", late: true))
        try same(try marks.between(noon + 1800, noon + 1801, text: text).first?.words, "Heard while the phone was away.")
    }

    await test("marked: what the relay sends is read as it is") {
        let sent = #"{"id":"tap-1","at":"2026-03-12T12:00:05.120Z","from":"voice","note":"The blue one","passage":[{"at":"2026-03-12T12:00:01.000Z","text":"Sam: Forty."}]}"#
        let mark = try JSONDecoder().decode(MarkedMoment.self, from: Data(sent.utf8))
        try same(mark.words, "Sam: Forty.")
        try expect(mark.date != .distantPast && mark.note == "The blue one", "\(mark)")
    }
}
