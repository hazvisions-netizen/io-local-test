import Foundation

/// Sound the glasses offer a second time (`KeptPassed.swift`): they may not write to their storage in their first 75 seconds, so
/// what the phone has fetched by then is still there. `K 1` makes the stand-in refuse as they do.
@MainActor func keptAgainTests(_ session: GlassesSession) async {
    func place() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("lens-again-\(UUID().uuidString)") }

    await test("sound fetched just after the glasses started is not taken twice, also after Lens was started again, and goes from the glasses later") {
        try await GlassesStorage.keep(session, on: true)
        let folder = place()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = GlassesAudio.Store(folder: folder)
        await responder.command("K 1")
        let first = try await GlassesStorage.drain(session, store: store)
        try expect(first.blocks >= 3 && first.again == 0 && first.owed != nil, "\(first)")
        try expect(try await GlassesStorage.amount(session).blocks == first.blocks, "the glasses let some go")
        // All of it went on to the relay.
        for file in store.waiting() { try FileManager.default.removeItem(at: file.url) }
        // The next fetch over the same connection reads none of it again.
        let second = try await GlassesStorage.drain(session, store: store, owed: first.owed)
        try expect(second == .init(blocks: 0, again: 0, owed: first.owed), "\(second)")
        // Lens was started again: it is offered whole, and known for what it is.
        let later = GlassesAudio.Store(folder: folder)
        let third = try await GlassesStorage.drain(session, store: later)
        try expect(third == .init(blocks: 0, again: first.blocks, owed: first.owed), "\(third)")
        try expect(later.waiting().isEmpty, "kept again")
        // The glasses may write now: told once more, they let it go.
        await responder.command("K 0")
        try expect(try await GlassesStorage.drain(session, store: later, owed: third.owed) == .init(), "still owed")
        try expect(try await GlassesStorage.amount(session).blocks == 0, "still held")
        try await GlassesStorage.keep(session, on: false)
    }

    await test("without a relay a refusal is not taken for a yes: the sound stays, its text is not made again, and it goes later") {
        try await GlassesStorage.keep(session, on: true)
        await responder.command("K 1")
        let folder = place()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = GlassesAudio.Store(folder: folder)
        let rules = KeptRules(done: { store.passed.contains($0, $1) }, wall: { 1_900_000_000_000 })
        let waits = try await GlassesStorage.amount(session).blocks
        let reader = KeptOnGlasses(session, rules)
        while let piece = try await reader.next() {
            store.pass(piece.boot, [piece.blocks])
            try await reader.letGo(piece.boot, piece.blocks)
        }
        try expect(try await GlassesStorage.amount(session).blocks == waits, "something was forgotten")
        try expect(try await KeptOnGlasses(session, rules).next() == nil, "it came again")
        // The same sound is not sent to a relay that is set up in the meantime.
        let drained = try await GlassesStorage.drain(session, store: store)
        try expect(drained.blocks == 0 && drained.again == waits, "\(drained)")
        await responder.command("K 0")
        try expect(try await KeptOnGlasses(session, rules).next() == nil, "it came again")
        try expect(try await GlassesStorage.amount(session).blocks == 0, "still held")
        try await GlassesStorage.keep(session, on: false)
    }

    await test("what was heard as it came is known, starts are told apart, and the oldest start is forgotten first") {
        let folder = place()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = GlassesAudio.Store(folder: folder)
        var memory = store.memory
        memory.boot = 7
        for seq: UInt32 in [3, 4, 5, 9] { memory.have.insert(seq) }
        store.memory = memory
        store.passLive()
        let known = GlassesAudio.Store(folder: folder).passed
        try expect([3, 4, 5, 9].allSatisfy { known.contains(7, $0) } && !known.contains(7, 6) && !known.contains(8, 3), "\(known)")
        store.pass(7, [2...10])
        try expect(store.passed.starts.map(\.have.runs) == [[[2, 11]]], "\(store.passed)")
        for boot in 100..<UInt32(100 + KeptPassed.most) { store.pass(boot, [0...0]) }
        try expect(!store.passed.contains(7, 3) && store.passed.contains(100, 0) && store.passed.starts.count == KeptPassed.most, "\(store.passed.starts.count)")
        // Glasses with an older firmware say nothing of whether they took it.
        try expect(GlassesStorage.Acked(["ok": 1]) == .unsaid && GlassesStorage.Acked(["acked": 0]) == .refused && GlassesStorage.Acked(["acked": 1, "left": 1]) == .taken(left: true), "the answer")
    }

    await test("a fetch that fails is tried again, later each time, and what is owed is told until the glasses take it") {
        var rounds: [UInt32?] = [], notes: [String] = [], came: [Int] = []
        await GlassesStorage.keepFetching(
            rest: .milliseconds(5), going: { rounds.count < 7 },
            fetch: { owed in
                rounds.append(owed)
                switch rounds.count {
                case 1, 2, 5: throw RNLink.Failure("cut")
                case 3: return .init(blocks: 4, owed: 77)
                case 4: return .init(owed: 77)
                default: return .init()
                }
            },
            note: { notes.append($0) }, came: { came.append($0) })
        try expect(rounds == [nil, nil, nil, 77, 77, 77, nil], "\(rounds)")
        try expect(came == [4] && notes.filter { $0.contains("cut") }.count == 2 && notes.filter { $0.contains("works again") }.count == 2, "\(came) \(notes)")
        // The link has gone: nothing is tried on it.
        await GlassesStorage.keepFetching(rest: .milliseconds(5), going: { false }, fetch: { _ in rounds.append(1); return .init() }, note: { _ in }, came: { _ in })
        try expect(rounds.count == 7, "fetched with no link")
    }
}
