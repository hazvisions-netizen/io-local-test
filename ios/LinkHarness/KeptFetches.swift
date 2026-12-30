import Foundation

/// Sound the glasses kept, read for Lens without a relay (`KeptFetch.swift`): nothing goes from the glasses before its text is
/// saved, and nothing comes twice. The glasses are the firmware's own log on a made-up chip.

private final class DoneList: @unchecked Sendable {
    private let lock = NSLock()
    private var all: Set<String> = []
    private var count = 0
    func add(_ boot: UInt32, _ blocks: ClosedRange<UInt32>) { lock.withLock { for one in blocks { all.insert("\(boot) \(one)") } } }
    func has(_ boot: UInt32, _ seq: UInt32) -> Bool { lock.withLock { all.contains("\(boot) \(seq)") } }
    func paused() { lock.withLock { count += 1 } }
    var pauses: Int { lock.withLock { count } }
}

@MainActor func keptFetchTests(_ session: GlassesSession) async {
    await test("without a relay kept sound stays on the glasses until its text is saved, and comes again whole after a cut") {
        try await GlassesStorage.keep(session, on: true)
        let waits = try await GlassesStorage.amount(session)
        try expect(waits.blocks >= 3 && waits.full > 0 && waits.full < 0.1, "\(waits)")
        let done = DoneList()
        let rules = KeptRules(done: { done.has($0, $1) }, pause: { done.paused() }, wall: { 1_900_000_000_000 })
        let first = KeptOnGlasses(session, rules)
        guard let piece = try await first.next() else { throw Failed(message: "nothing came") }
        try expect(piece.boot == 0x0A11_D0E5 && piece.blocks.lowerBound == 0 && piece.samples.count >= 16_000 && piece.sure, "\(piece.boot) \(piece.blocks) \(piece.samples.count)")
        try expect(piece.began.map { $0.timeIntervalSince1970 >= 1_800_000_000 && $0.timeIntervalSince1970 < 1_800_000_200 } == true, "\(String(describing: piece.began))")
        try expect(done.pauses >= piece.blocks.count, "live sound was not let first: \(done.pauses)")
        // Asked again, or after a cut: the same, and as much waits as before.
        try expect(try await first.next() == piece, "another stretch the second time")
        try expect(try await GlassesStorage.amount(session) == waits, "something was forgotten")
        try expect(try await KeptOnGlasses(session, rules).next() == piece, "another stretch after a cut")
        // Saved, but the link went before the glasses were told: what is done is passed over and then forgotten.
        done.add(piece.boot, piece.blocks)
        let later = KeptOnGlasses(session, rules)
        var blocks = piece.blocks.count
        var from = piece.blocks.upperBound
        while let more = try await later.next() {
            try expect(more.blocks.lowerBound > from, "\(more.blocks) after \(from)")
            blocks += more.blocks.count
            from = more.blocks.upperBound
            done.add(more.boot, more.blocks)
            try await later.letGo(more.boot, more.blocks)
        }
        try expect(blocks == waits.blocks, "\(blocks) of \(waits.blocks)")
        try expect(try await GlassesStorage.amount(session).blocks == 0, "still held")
        try expect(try await KeptOnGlasses(session, rules).next() == nil, "something came after all was done")
        try await GlassesStorage.keep(session, on: false)
    }

    await test("kept sound recorded in a pause is passed over and forgotten") {
        try await GlassesStorage.keep(session, on: true)
        let rules = KeptRules(done: { _, _ in false }, leaveOut: { from, to in from < to }, wall: { 1_900_000_000_000 })
        try expect(try await KeptOnGlasses(session, rules).next() == nil, "it came")
        try expect(try await GlassesStorage.amount(session).blocks == 0, "still held")
        try await GlassesStorage.keep(session, on: false)
    }

    await test("older blocks on the phone come by when they were recorded, and a file goes only when its text is saved") {
        try await GlassesStorage.keep(session, on: true)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("lens-keptfiles-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = GlassesAudio.Store(folder: folder)
        let count = try await GlassesStorage.drain(session, store: store, wall: { 1_900_000_000_000 }).blocks
        try await GlassesStorage.keep(session, on: false)
        let done = DoneList()
        let phone = KeptOnPhone(store: store, rules: KeptRules(done: { done.has($0, $1) }, wall: { 1_900_000_000_000 }))
        guard let piece = try await phone.next() else { throw Failed(message: "nothing came") }
        try expect(piece.blocks.lowerBound == 0 && piece.began != nil && store.waiting().count == count, "\(piece.blocks), \(store.waiting().count) of \(count)")
        phone.letGo(piece.boot, piece.blocks)
        try expect(store.waiting().count == count - piece.blocks.count, "\(store.waiting().count) left")
        // Done, and Lens was ended before the file went.
        for file in store.waiting() { done.add(file.boot, file.seq...file.seq) }
        try expect(try await phone.next() == nil && store.waiting().isEmpty, "came again")

        // What was heard as it came is known from what the phone has had, less what is still on its disk.
        var memory = store.memory
        memory.boot = 7
        for seq: UInt32 in [3, 4, 5, 6, 9] { memory.have.insert(seq) }
        store.memory = memory
        try Data([1]).write(to: folder.appendingPathComponent("00000007-0000000005.live"))
        let had = store.heardLive()
        try expect(had?.boot == 7 && had?.runs == [3...4, 6...6, 9...9], "\(String(describing: had))")
    }

    await test("a long stretch ends at a breath, and at a block that is missing") {
        // Blocks of twelve quiet frames, 240 ms each, straight after one another but where it is said.
        func block(_ seq: UInt32, at: UInt32) -> KeptBlock {
            var raw = [UInt8](repeating: 0xFF, count: 2048)
            raw.replaceSubrange(0..<24, with: [0x41, 0x4F, 1, 1, 1, 0, 0, 0] + [seq, at].flatMap { v in (0..<4).map { UInt8(truncatingIfNeeded: v >> ($0 * 8)) } } + [UInt8](repeating: 0, count: 8))
            (raw[24], raw[25], raw[2044], raw[2045]) = (0, 12, 2, 0)
            let check = RNLink.crc16(Data(raw[0..<2046]))
            (raw[2046], raw[2047]) = (UInt8(check & 0xFF), UInt8(check >> 8))
            return KeptBlock(GlassesAudio.Block(Data(raw))!, began: nil)
        }
        let plain = (0..<300).map { block(UInt32($0), at: UInt32($0) * 240) }
        try expect(GlassesAudio.stretch(Array(plain.prefix(200)), ended: false) == nil, "ended without a reason")
        try expect(GlassesAudio.stretch(Array(plain.prefix(200)), ended: true) == 200, "the end")
        try expect(GlassesAudio.stretch(plain, ended: false) == 250, "\(String(describing: GlassesAudio.stretch(plain, ended: false)))")
        let breath = (0..<300).map { block(UInt32($0), at: UInt32($0) * 240 + ($0 >= 150 ? 300 : 0)) }
        try expect(GlassesAudio.stretch(breath, ended: false) == 150, "not at the breath")
        try expect(GlassesAudio.stretch(Array(plain[0..<5] + plain[6..<9]), ended: false) == 5, "not at the missing one")
    }
}
