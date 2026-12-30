import Foundation

/// Looking back without a relay: finding by words and by time, what of an answer is believed, deleting, and the speed of it on a year of
/// text. The text is made up; the provider is played; the store is a real file.
///
/// Apple's embeddings were measured for this on 29 Dec 2026 (macOS 27.0.1, M-series Mac), on 56 made-up lines and 24 questions, and left out.
/// Of the 12 questions that share a word with their line, the index of words had all 12 first; `NLEmbedding` for sentences 5, and
/// `NLContextualEmbedding` 7. Of the 12 that say it in other words, the first ten held the right line for 2, 7 and 6: but ten of 56 lines is a sixth
/// of everything, and a year has a million. It would cost 12 ms a line (over 3 hours for a year) and 2 KB a line, against 0.1 KB of text.
/// Looking for a word's nearest neighbours too (`wordEmbedding`) found one more.
///
/// Apple's model was really asked 14 questions about such lines the same day, by the rules and the form in `PhoneMemory`: it made nothing up, and said of
/// all three that had no answer that there was none. But it named one promise where there were several, and answered two beside the point; 7 to 16 s each.

private var calendar: Calendar { Calendar.current }
/// A Thursday.
private let now = Calendar.current.date(from: DateComponents(year: 2026, month: 3, day: 12, hour: 15, minute: 4))!
private func at(_ month: Int, _ day: Int, _ hour: Int, _ minute: Int = 0) -> Date { calendar.date(from: DateComponents(year: 2026, month: month, day: day, hour: hour, minute: minute))! }

private func folder() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("lens-memory-\(UUID().uuidString)") }

/// Two weeks of talk.
private let talk: [(Date, String)] = [
    (at(2, 20, 10), "The boiler man said the pressure valve is worn out."),
    (at(3, 3, 12, 40), "So how was the trip?"),
    (at(3, 3, 12, 41), "Lovely. Listen, I'll send you the drawings for the kitchen by Friday."),
    (at(3, 3, 12, 41), "No rush."),
    (at(3, 3, 18, 5), "Can someone put the bins out?"),
    (at(3, 7, 11), "Okay, about the fence. It goes on your side of the line."),
    (at(3, 7, 11, 1), "And we split the cost sixty forty."),
    (at(3, 7, 11, 1), "Agreed. I will call the carpenter on Monday."),
    (at(3, 10, 14, 14), "Dana wants 4,000 more for the board game."),
    (at(3, 11, 15, 30), "The dentist found a crack in the back left one."),
    (at(3, 11, 20, 10), "She is allergic to shellfish."),
    (at(3, 12, 9, 15), "The meeting moved to half past three."),
    (at(3, 12, 15, 4), "Hey Claude, what did we agree about the fence?"),
]

private func filled(_ all: [(Date, String)] = talk, in place: URL = folder()) throws -> KeptText {
    let text = try KeptText(folder: place)
    try text.add(all.map { .init(at: $0.0, text: $0.1) })
    return text
}

private final class Told: @unchecked Sendable {
    private let lock = NSLock()
    private var all: [PastAnswer] = []
    func add(_ one: PastAnswer) { lock.withLock { all.append(one) } }
    var last: PastAnswer? { lock.withLock { all.last } }
}

private func memory(_ text: KeptText, _ ai: PhoneFirst = PhoneFirst(account: client()), keeps: Bool = true, told: Told = Told()) -> PhoneMemory {
    PhoneMemory(text: { text }, ai: { ai }, keeps: { keeps }, now: { now }, told: { told.add($0) })
}

/// What a model fills in.
private func form(_ answer: String, _ lines: [Int], _ agreed: [JSONValue] = [], found: Bool = true) -> JSONValue {
    ["found": .bool(found), "answer": .string(answer), "lines": .array(lines.map(JSONValue.int)), "agreed": .array(agreed)]
}
private func promise(_ who: String, _ what: String, _ when: String, _ line: Int) -> JSONValue { ["who": .string(who), "what": .string(what), "by_when": .string(when), "line": .int(line)] }
private func user(_ body: JSONValue) -> String { body["messages"]?[0]?["content"]?.string ?? "" }

@MainActor func memoryTests() async {
    await test("memory: the time in a question is understood, and what is left are the words to look for") {
        func day(_ month: Int, _ day: Int, _ days: Int = 1) -> Range<Date> { at(month, day, 0)..<calendar.date(byAdding: .day, value: days, to: at(month, day, 0))! }
        let lunch = 11 * 60 + 30..<14 * 60 + 30
        for (text, days, hours, words) in [
            ("what did I say yesterday afternoon", day(3, 11), 12 * 60..<18 * 60, []),
            ("at lunch on Tuesday", day(3, 10), lunch, []),
            ("What did I promise Alice during our lunch?", nil, lunch, ["alice"]),
            ("what did we agree about the fence", nil, nil, ["fence"]),
            ("What did the dentist say this morning?", day(3, 12), 5 * 60..<12 * 60, ["dentist"]),
            ("what did he tell me last night", day(3, 11), 19 * 60..<28 * 60, []),
            ("the day before yesterday", day(3, 10), nil, []),
            ("what did I promise to finish by Friday", nil, nil, ["finish", "friday"]),
            ("what did we say about Monday's meeting", nil, nil, ["monday", "meeting"]),
            ("who called last Thursday around 3 pm", day(3, 5), 14 * 60 + 15..<16 * 60, ["called"]),
            ("the boiler in February", day(2, 1, 28), nil, ["boiler"]),
            ("the boiler on December 24th", at(3, 1, 0) > now ? nil : calendar.date(from: DateComponents(year: 2025, month: 12, day: 24))!..<calendar.date(from: DateComponents(year: 2025, month: 12, day: 25))!, nil, ["boiler"]),
            ("three days ago", day(3, 9), nil, []),
            ("fence since Monday", at(3, 9, 0)..<at(3, 13, 0), nil, ["fence"]),
            ("we may march on", nil, nil, ["may", "march"]),
            ("2026-03-07 carpenter", day(3, 7), nil, ["carpenter"]),
            ("last weekend", day(3, 7, 2), nil, []),
            ("the last 3 days", at(3, 9, 0)..<at(3, 13, 0), nil, []),
        ] as [(String, Range<Date>?, Range<Int>?, [String])] {
            let made = MemoryQuestion(text, now: now)
            try same(made.days, days, "days of: \(text)")
            try same(made.hours, hours, "hours of: \(text)")
            try same(made.words, words, "words of: \(text)")
        }
        for (text, kind) in [("What did I promise?", .promises), ("what did I say I'd do for Sam", .promises), ("what do I have to do", .promises), ("what did we decide about the car", .agreements), ("where are my keys", .plain)] as [(String, MemoryQuestion.Kind)] {
            try same(MemoryQuestion(text, now: now).kind, kind, text)
        }
        for text in ["What did I promise Alice?", "what did we agree about the fence", "remind me what we agreed", "Do you remember who called?", "what did Dana say yesterday"] { try expect(MemoryQuestion.isPast(text), text) }
        for text in ["What did Einstein say about time?", "who wrote Dune", "set a timer", "what should we eat", "how tall is he"] { try expect(!MemoryQuestion.isPast(text), text) }
        try same(MemoryQuestion("last night", now: now).spans(now: now), [at(3, 11, 19)..<at(3, 12, 4)])
        try same(MemoryQuestion("at lunch", now: now).spans(now: now).count, 14)
    }

    await test("memory: words are found in any form, with the lines around them, and times narrow it") {
        let text = try filled(talk.dropLast())
        try expect(text.indexed, "this SQLite has no index of words")
        func look(_ asked: String) throws -> [String] {
            let one = MemoryQuestion(asked, now: now)
            return try text.passages(.init(words: one.words, spans: one.spans(now: now))).found.first?.lines.map(\.text) ?? []
        }
        try same(try look("fences").count, 3)
        try same(try look("carpenters fence").first, "Okay, about the fence. It goes on your side of the line.")
        try same(try look("DRAWING kitchens"), ["So how was the trip?", "Lovely. Listen, I'll send you the drawings for the kitchen by Friday.", "No rush."])
        try same(try look("fence yesterday"), [])
        try same(try look("dentist yesterday afternoon"), ["The dentist found a crack in the back left one."])
        try same(try look("dentist yesterday morning"), [])
        try same(try text.passages(.init(words: ["kitch"], typing: true)).found.count, 1)
        try same(try text.passages(.init(words: MemoryQuestion("\"fence\" OR (* NEAR( said:x", now: now).words)).found.count, 1, "signs of the index in what was typed")
        // Each line once, though two were found in it.
        let both = try text.passages(.init(words: ["fence", "carpenter"])).found
        try same(both[0].hits.count, 2)
        try same(both[0].lines.count, 3)
        // Accents, Hindi, and writing without spaces.
        try text.add([.init(at: now, text: "Das B\u{FC}ro \u{F6}ffnet um neun."), .init(at: now, text: "\u{915}\u{932} \u{92C}\u{93E}\u{930}\u{93F}\u{936} \u{939}\u{94B}\u{917}\u{940}"), .init(at: now, text: "\u{660E}\u{65E5}\u{306F}\u{4F1A}\u{8B70}\u{304C}\u{3042}\u{308A}\u{307E}\u{3059}")])
        for word in ["buro", "\u{92C}\u{93E}\u{930}\u{93F}\u{936}", "\u{4F1A}\u{8B70}"] { try same(try text.passages(.init(words: [word])).found.count, 1, word) }
        try same(try text.passages(.init(words: ["\u{92C}"])).found.count, 0, "a piece of a Hindi word")
    }

    await test("memory: what was taken for television is looked through only when it is asked about") {
        let place = folder(), text = try filled(in: place)
        try text.add([.init(at: at(3, 10, 21), text: "The fence is on fire, captain.", mark: .media), .init(at: at(3, 10, 21, 1), text: "Then we take the tunnel.", mark: .saidMedia),
                      .init(at: at(3, 10, 21, 2), text: "Shall we go to bed?", mark: .saidReal, own: true)])
        let look = memory(text)
        try expect(try !look.search("fence", in: text).passages.contains { $0.lines.contains { $0.mark.isMedia } }, "television among what was found")
        try same(try look.search("tunnel", in: text).passages.count, 0)
        // Nor does it come along with a line beside it.
        try same(try look.search("bed", in: text).passages.map { $0.lines.map(\.text) }, [["Shall we go to bed?"]])
        try same(try look.search("on Tuesday", in: text).passages.flatMap(\.lines).count, 2)
        try same(try look.find(MemoryQuestion("who took the tunnel in the movie on Tuesday", now: now), question: "who took the tunnel in the movie on Tuesday", in: text).passages.first?.lines.map(\.mark), [.media, .saidMedia, .saidReal])
        // By reading through, as for writing without spaces, it is the same.
        try text.add([.init(at: at(3, 10, 22), text: "\u{4F1A}\u{8B70}", mark: .media)])
        try same(try text.passages(.init(words: ["\u{4F1A}\u{8B70}"])).found.count, 0)
        try same(try text.passages(.init(words: ["\u{4F1A}\u{8B70}"], media: true)).found.count, 1)
        // The page of a day shows all of it, and what is known of a line outlives the file being closed.
        let shown = try KeptText(folder: place).conversations([at(3, 10, 0)..<at(3, 11, 0)], media: true).flatMap(\.lines)
        try same(shown.map(\.mark), [.none, .media, .saidMedia, .saidReal, .media])
        try same(shown.map(\.own), [nil, nil, nil, true, nil])
    }

    await test("memory: with a day's text go the moments marked on it and what was written up of it") {
        let place = folder(), store = DayStore(folder: place), marks = MarkedMoments(folder: place)
        try store.change { kept in
            kept.days = [DayNotes(day: "2026-03-10", gist: ["one"]), DayNotes(day: "2026-03-11", gist: ["two"])]
            kept.evening = .init(day: "2026-03-11", lines: ["two"], at: now)
        }
        try store.forget(["2026-03-11"])
        try same(try DayStore(folder: place).now.days.map(\.day), ["2026-03-10"])
        try expect(try store.now.evening == nil, "the summary is still there")
        for (id, when, waits) in [("a", at(3, 10, 9), false), ("b", at(3, 11, 9), false), ("c", at(3, 11, 10), true)] { try marks.add(.init(id: id, at: when, waits: waits)) }
        try marks.removeAll(from: at(3, 11, 0), to: at(3, 12, 0))
        try same(try marks.between(.distantPast, .distantFuture, text: nil).map(\.id), ["a"])
        try same(marks.waiting.map(\.id), ["c"])
    }

    await test("memory: text from before there was an index is found too, and a file is opened again as it was") {
        let place = folder()
        do {
            let old = try filled(in: place)
            try old.lock.withLock { for sql in ["DROP TRIGGER lines_in", "DROP TRIGGER lines_out", "DROP TABLE said"] { try old.run(sql) } }
        }
        for _ in 0..<2 { try same(try KeptText(folder: place).passages(.init(words: ["boiler"])).found.count, 1) }
    }

    await test("memory: an answer names its lines, only the passages found are sent, and the time comes from the phone") {
        let told = Told()
        Stub.play { _ in .json(Say.claude(form("On your side of the line, cost split sixty forty.", [1, 2, 1, 99], [promise("", "Call the carpenter", "on Monday", 3), promise("Sam", "Split the cost", "by June", 2), promise("", "Paint the boat", "", 3), promise("", "Call the carpenter", "", 42)]).text)) }
        let made = try await memory(try filled(), told: told).answer("What did we agree about the fence?")
        try same(made.text, "On your side of the line, cost split sixty forty.")
        try same(made.lines.map(\.text), ["Okay, about the fence. It goes on your side of the line.", "And we split the cost sixty forty."])
        try same(made.short, "On your side of the line, cost split sixty forty. (Sat 11:00 AM +1)")
        try same(made.by, .account)
        // What no line says is not in the list; a name and a day that were not said are left empty.
        try same(made.items.map { [$0.who, $0.what, $0.byWhen, $0.line.text] }, [["", "Call the carpenter", "on Monday", "Agreed. I will call the carpenter on Monday."], ["", "Split the cost", "", "And we split the cost sixty forty."]])
        try same(told.last?.id, made.id)
        try same(Stub.asked.count, 1)
        let sent = user(Stub.asked[0].body)
        try expect(sent.contains("[1] Sat 11:00 AM: Okay, about the fence."), sent)
        for other in ["boiler", "dentist", "kitchen", "Hey Claude"] { try expect(!sent.contains(other), "\(other) was sent") }
    }

    await test("memory: an answer that names no line, or says a figure or a name that is in none, is not shown: the lines are") {
        for (reply, why) in [
            (form("On your side.", []), "names nothing"), (form("On your side.", [77]), "a line that is not there"), (form("On your side, for 900.", [1]), "a figure"),
            (form("It goes where Bernard wants the line.", [1]), "a name"), (form("They bought a tractor.", [1]), "nothing of the line"), (form("", [1]), "nothing"),
        ] {
            Stub.play { _ in .json(Say.claude(reply.text)) }
            let made = try await memory(try filled()).answer("What did we agree about the fence?")
            try expect(made.text.isEmpty && !made.why.isEmpty, "\(why): \(made.text)")
            try expect(made.short.hasPrefix("Heard: \"") && made.short.contains("fence") && made.short.hasSuffix("(Sat 11:00 AM)"), "\(why): \(made.short)")
            try same(made.passages.count, 1)
        }
        // "4,000" is a figure of the line, written either way, and so is one said in words.
        for text in ["4000 more", "Dana wants 4,000 more."] { try expect(PhoneMemory.holds(text, against: ["dana", "wants", "4000", "more"], asked: []), text) }
        try expect(PhoneMemory.holds("Split 60 to 40", against: ["split", "sixty", "forty"], asked: []), "sixty")
    }

    await test("memory: nothing found is said, with nothing asked of anyone, and never filled in") {
        Stub.play { _ in .json(Say.claude("Invented.")) }
        let made = try await memory(try filled()).answer("What did we agree about the submarine?")
        try same([made.text, made.short], ["", "Not in what I heard."])
        try expect(made.passages.isEmpty && made.items.isEmpty, "passages")
        try same(Stub.asked.count, 0)
        let off = try await memory(try filled([]), keeps: false).answer("What did I promise?")
        try same(off.short, "Not in what I heard. Live talk is not kept: see Memory in Lens.")
        // Found, but the model says the answer is not in it: that is said, and the passages can be seen.
        Stub.play { _ in .json(Say.claude(form("", [], found: false).text)) }
        let not = try await memory(try filled()).answer("How high is the fence?")
        try same([not.text, not.short, not.why], ["", "Not in what I heard.", PhoneMemory.notThere])
        try same(not.passages.count, 1)
    }

    await test("memory: promises are found by how they sound, at the time that was named, and who said it is only told where it is known") {
        let text = try filled()
        try text.add([.init(at: at(3, 11, 9), text: "I'll bring the ladder back tomorrow.", own: true), .init(at: at(3, 11, 9, 40), text: "I'll pay for the paint.", own: false)])
        Stub.play { _ in .json(Say.claude(form("Bring the ladder back tomorrow.", [1], [promise("You", "Bring the ladder back", "tomorrow", 1), promise("", "Pay for the paint", "", 2)]).text)) }
        let made = try await memory(text).answer("What did I promise yesterday morning?")
        try same(made.items.map { [$0.who, $0.what, $0.byWhen] }, [["You", "Bring the ladder back", "tomorrow"], ["Somebody else", "Pay for the paint", ""]])
        let sent = user(Stub.asked[0].body)
        try expect(sent.contains("[1] Wed 9:00 AM (the wearer): I'll bring") && sent.contains("(somebody else): I'll pay") && !sent.contains("drawings"), sent)
        // No name is in the text. That lunch is still what was meant.
        _ = try await memory(text).answer("What did I promise Alice at lunch on March 3?")
        try expect(user(Stub.asked[1].body).contains("drawings for the kitchen"), user(Stub.asked[1].body))
        // With a word that was never said, and no time: nothing, not somebody's other promise.
        try same(try await memory(text).answer("What did I promise Bartholomew?").passages.count, 0)
        try same(try await memory(text).answer("What did I promise Bartholomew?", ["from": "2026-02-26", "to": "2026-03-12", "words": ["Bartholomew"]]).passages.count, 0, "days the model named")
        try same(try await memory(text).answer("What did Bartholomew say last month?").passages.count, 0, "a month of other talk")
    }

    await test("memory: with no AI, or one that cannot be reached, the passages are the answer, and Apple's model stands in where it can") {
        Stub.lay()
        let alone = try await memory(try filled(), PhoneFirst()).answer("What did the dentist say yesterday?")
        try same(alone.short, "Heard: \"The dentist found a crack in the back left one.\" (Wed 3:30 PM)")
        try expect(alone.why.hasPrefix("No AI is set up"), alone.why)
        try same(Stub.asked.count, 0)
        // Asked for a time that has text, but not the word: on the glasses that is no answer.
        try same(try await memory(try filled(), PhoneFirst()).answer("What did Zoe say yesterday?").short, "Not in what I heard.")
        let phone = FakePhone(.success(AIReply(text: "", data: form("A crack in the back left one.", [1]))))
        let made = try await memory(try filled(), PhoneFirst(phone: phone)).answer("What did the dentist say yesterday?")
        try same(made.short, "A crack in the back left one. (Wed 3:30 PM)")
        try same(made.by, .phone)
        // It tends to name one promise of several, so it is not said to be all.
        let one = FakePhone(.success(AIReply(text: "", data: form("Send the drawings.", [2]))))
        try same(try await memory(try filled(), PhoneFirst(phone: one)).answer("What did I promise on March 3?").short, "At least: Send the drawings. (Mar 3 12:41 PM)")
        let meter = freshMeter()
        meter.cap = .init(dollars: 0)
        let capped = try await memory(try filled(), PhoneFirst(account: client(meter: meter))).answer("What did the dentist say yesterday?")
        try expect(capped.text.isEmpty && !capped.why.isEmpty && capped.passages.count == 1, capped.why)
        // A passage longer than there is room for is cut to the lines that were found.
        let long = KeptText.Passage(lines: (0..<100).map { .init(id: $0, at: now, text: String(repeating: "x", count: 76)) }, hits: [50], score: 1)
        let fit = PhoneMemory.fitting([long], 1000)
        try same(fit.kept[0].lines.map(\.id), [50])
        try expect(fit.cut, "not said to be cut")
    }

    await test("memory: a question called out goes the same way, with or without a model to sort it") {
        let text = try filled(), ai = PhoneFirst(account: client()), prompts = AskPrompts(rules: .shared)
        Stub.play { body in
            let system = body["system"]?.string ?? body["system"]?[0]?["text"]?.string ?? ""
            if system == prompts.sort { return .json(["content": [["type": "tool_use", "name": "recall", "input": ["from": "2026-03-01", "to": "2026-03-12", "words": ["fence"]]]], "stop_reason": "tool_use", "usage": ["input_tokens": 1, "output_tokens": 1]]) }
            return .json(Say.claude(system == PhoneMemory.system ? form("Sixty forty.", [2]).text : "Plain."))
        }
        func mind(_ ai: PhoneFirst) -> PhoneMind {
            let memory = memory(text, ai)
            return PhoneMind(.init(recogniser: { _ in throw SpeechFailure.recogniser("none") }, ai: { ai }, translation: PhoneTranslation(), settings: { .init() }, day: { .init() }, now: { now }, past: { try await memory.reply($0, $1) }))
        }
        let one = mind(ai)
        try same(try await one.answer("How are we doing the thing by the garden?"), ["answer": "Sixty forty. (Sat 11:01 AM)", "from": "memory", "when": .string(PhoneMind.stamp(at(3, 7, 11, 1)))])
        try same(await one.glance()["lastAnswer"], "Sixty forty. (Sat 11:01 AM)")
        await one.forgetAnswer()
        try same(await one.glance()["lastAnswer"], await mind(ai).glance()["lastAnswer"], "it is still on the dashboard")
        let phone = FakePhone(.success(AIReply(text: "", data: form("The valve is worn out.", [1]))))
        try same(try await mind(PhoneFirst(phone: phone)).answer("What did the boiler man tell me?")["answer"], "The valve is worn out. (Feb 20 10:00 AM)")
        try same(phone.asked.count, 1, "it was answered as a plain question too")
    }

    await test("memory: what is deleted is gone from the lines, from the index and from the file") {
        let place = folder(), file = place.appendingPathComponent("heard.sqlite")
        let text = try filled(in: place)
        func there(_ word: String) throws -> Bool { try Data(contentsOf: file).range(of: Data(word.utf8)) != nil }
        try expect(try there("dentist") && there("shellfish"), "the file is not read")
        let line = try text.passages(.init(words: ["dentist"])).found[0]
        try text.delete(line.hits)
        try same(try text.passages(.init(words: ["dentist"])).found.count, 0)
        try expect(try !there("dentist"), "the line, or its word in the index, is still in the file")
        try expect(try there("shellfish"), "the next line went too")
        try text.delete(from: at(3, 7, 0), to: at(3, 8, 0))
        try same(try text.counts([at(3, 3, 0), at(3, 7, 0), at(3, 8, 0), at(3, 13, 0)]), [4, 0, 4])
        for word in ["carpent", "sixty"] { try expect(try !there(word), "\(word) is still in the file") }
        try text.deleteAll()
        try same(try text.passages(.init(words: ["boiler"])).found.count, 0)
        for word in ["boiler", "shellfish", "kitchen"] { try expect(try !there(word), "\(word) is still in the file") }
        try text.add(.init(at: now, text: "The boiler is new."))
        try same(try text.passages(.init(words: ["boiler"])).found.count, 1, "nothing can be found after all was deleted")
    }

    await test("memory: a year of talk is searched in no time") {
        // 3,000 lines a day, 1.1 million in all: some eight hours of talk around the wearer every day.
        let common = "so I was going to say that the house work people time day good right think know really want come back look see make take kids car dinner school week money phone door water table".split(separator: " ").map(String.init)
        let rare = (0..<20_000).map { "w\(String($0, radix: 36))x" }
        var seed: UInt64 = 7
        func roll(_ most: Int) -> Int { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Int(seed >> 33) % most }
        let place = folder(), text = try KeptText(folder: place)
        defer { try? FileManager.default.removeItem(at: place) }
        let start = calendar.date(byAdding: .day, value: -365, to: calendar.startOfDay(for: now))!
        let clock = ContinuousClock()
        func ms(_ taken: Duration) -> String { String(format: "%.1f ms", Double(taken.components.attoseconds) / 1e15 + Double(taken.components.seconds) * 1000) }
        let filling = try clock.measure {
            for day in 0..<365 {
                try text.add((0..<3000).map { line in
                    let words = (0..<8).map { _ in common[roll(common.count)] } + (0..<2).map { _ in rare[roll(rare.count)] }
                    return .init(at: start + Double(day) * 86_400 + 8 * 3600 + Double(line) * 16, text: day == 200 && line == 1500 ? "We split the cost of the fence sixty forty." : words.joined(separator: " "))
                })
            }
        }
        let size = try FileManager.default.attributesOfItem(atPath: place.appendingPathComponent("heard.sqlite").path)[.size] as? Int ?? 0
        log("     1,095,000 lines: \((size) / 1_000_000) MB, written in \(ms(filling))")
        func timed(_ name: String, most: Double, _ work: () throws -> Void) throws {
            var all = try (0..<5).map { _ in try clock.measure(work) }
            all.sort()
            log("     \(name): \(ms(all[2]))")
            try expect(all[2] < .milliseconds(most), "\(name) took \(ms(all[2]))")
        }
        try timed("one rare word", most: 50) { try same(try text.passages(.init(words: ["fence"])).found.count, 1) }
        try timed("a word in 1 of 5 lines", most: 2000) { _ = try text.passages(.init(words: ["money"])) }
        try timed("a common and a rare word", most: 2000) { try expect(try text.passages(.init(words: ["money", rare[5]])).found.count > 1, "nothing") }
        try timed("a rare word within one afternoon", most: 50) { _ = try text.passages(.init(words: [rare[5]], spans: MemoryQuestion("last Tuesday afternoon", now: now).spans(now: now))) }
        try timed("a common word within one afternoon", most: 2000) { _ = try text.passages(.init(words: ["money"], spans: MemoryQuestion("last Tuesday afternoon", now: now).spans(now: now))) }
        try timed("all of one afternoon", most: 100) { _ = try text.conversations(MemoryQuestion("last Tuesday afternoon", now: now).spans(now: now)) }
        try timed("the dots of a month", most: 100) { _ = try text.counts((0...31).map { start + Double($0) * 86_400 }) }
        try timed("one more line", most: 100) { try text.add(.init(at: now, text: "So that was that.")) }
        try timed("deleting one line", most: 200) { try text.delete(try text.passages(.init(words: [rare[roll(rare.count)]]), most: 1).found[0].hits) }
        try timed("the same words without the index", most: 5000) { _ = try text.passages(.init(words: ["\u{4F1A}\u{8B70}"])) }
    }
}
