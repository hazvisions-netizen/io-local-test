import Foundation

/// The sound the glasses kept while the phone was away, read so that nothing is given up before it was used: for Lens without
/// a relay, which turns it into text itself (`KeptSound`). With a relay it is `GlassesStorage.drain`, which tells the glasses to
/// forget a block as soon as it is on the phone.
struct KeptPiece: Sendable, Equatable {
    /// The start of the glasses it is from.
    let boot: UInt32
    let blocks: ClosedRange<UInt32>
    let samples: [Int16]
    /// When it was recorded; nil when the glasses never knew the time.
    let began: Date?
    /// False when `began` is the earliest it can have been.
    let sure: Bool
}

/// What decides which blocks are read and when.
struct KeptRules: Sendable {
    /// Already used, so not to come again.
    var done: @Sendable (UInt32, UInt32) throws -> Bool
    /// Recorded when nothing was to be kept: passed over, and forgotten with what is around it.
    var leaveOut: @Sendable (Date, Date) async -> Bool = { _, _ in false }
    /// Waited for before each block is asked for: live sound goes first.
    var pause: @Sendable () async throws -> Void = {}
    /// The phone's own measure of when a start's clock read 0, in milliseconds since 1970.
    var offset: @Sendable (UInt32) -> Int64? = { _ in nil }
    var wall: @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }

    /// When a block was recorded, from when its start's clock read 0. A time still to come is no time.
    fileprivate func began(_ block: GlassesAudio.Block, _ zero: Int64?) -> Date? {
        guard let zero, zero > 0, zero + Int64(block.t0) <= wall() + 60_000 else { return nil }
        return Date(timeIntervalSince1970: Double(zero + Int64(block.t0)) / 1000)
    }

    fileprivate func leavesOut(_ block: GlassesAudio.Block, _ began: Date?) async -> Bool {
        guard let began else { return false }
        return await leaveOut(began, began + Double(GlassesAudio.span(block)) / 1000)
    }
}

/// A block with what is looked at again and again about it.
struct KeptBlock: Sendable {
    let block: GlassesAudio.Block
    let began: Date?
    let span: Int

    init(_ block: GlassesAudio.Block, began: Date?) {
        (self.block, self.began, span) = (block, began, GlassesAudio.span(block))
    }
}

extension GlassesAudio {
    /// The sound in a full block as the glasses make them now: twelve frames.
    static let blockSeconds = 0.24
    /// A stretch that runs to its full length is ended at a quiet moment like this, if one came after this long.
    static let breathMs = 200, breathAfterMs = 20_000

    /// How many of these blocks (in order) are the first stretch, or nil when more are needed to tell. `ended`: no more are coming.
    static func stretch(_ blocks: [KeptBlock], ended: Bool) -> Int? {
        guard let first = blocks.first?.block else { return nil }
        var last = first
        var end = first.t0 &+ UInt32(blocks[0].span)
        var breath: Int?
        for (at, one) in blocks.enumerated().dropFirst() {
            let block = one.block
            let quiet = Int(Int32(bitPattern: block.t0 &- end))
            // As in `piece`, which joins them.
            if block.boot != last.boot || block.seq != last.seq + 1 || block.gap || quiet > joinMs || quiet < -frameMs { return at }
            let long = Int(Int32(bitPattern: end &- first.t0))
            if long >= breathAfterMs, quiet >= breathMs || last.closedEarly { breath = at }
            if long >= pieceMs { return breath ?? at }
            end = block.t0 &+ UInt32(one.span)
            last = block
        }
        return ended ? blocks.count : nil
    }

    fileprivate static func kept(_ blocks: ArraySlice<KeptBlock>, sure: Bool) -> KeptPiece? {
        guard let first = blocks.first, let piece = piece(from: blocks.map(\.block)), piece.blocks > 0 else { return nil }
        let last = blocks[blocks.startIndex + piece.blocks - 1].block
        return KeptPiece(boot: first.block.boot, blocks: first.block.seq...last.seq, samples: piece.samples, began: first.began, sure: sure)
    }
}

/// What is on the glasses' own storage, oldest first. One of these for each connection.
actor KeptOnGlasses {
    private let session: GlassesSession
    private let rules: KeptRules

    private struct Page {
        let one: KeptBlock
        let sure: Bool
        /// Its place on the glasses.
        let place: UInt32
    }

    /// Read and not yet used, in order.
    private var pages: [Page] = []
    /// Where reading goes on; 0 is the oldest there is.
    private var at: UInt32 = 0
    private var ended = false
    /// Pages gone by since the glasses were last told, and whether there is anything to tell.
    private var passed = 0

    init(_ session: GlassesSession, _ rules: KeptRules) {
        (self.session, self.rules) = (session, rules)
    }

    /// The oldest stretch that is not done, or nil. It stays on the glasses until `letGo`.
    func next() async throws -> KeptPiece? {
        let before = pages.count
        pages = try pages.filter { try !rules.done($0.one.block.boot, $0.one.block.seq) }
        passed += before - pages.count
        ended = false
        while true {
            if let count = GlassesAudio.stretch(pages.map(\.one), ended: ended) {
                return GlassesAudio.kept(pages.map(\.one).prefix(count), sure: pages[0].sure)
            }
            if ended {
                // Nothing left but what was done before, or is damaged.
                try await tell()
                return nil
            }
            try await rules.pause()
            try await read()
        }
    }

    /// Its text is saved: the glasses may forget it, and what lies before it.
    func letGo(_ boot: UInt32, _ blocks: ClosedRange<UInt32>) async throws {
        let before = pages.count
        pages.removeAll { $0.one.block.boot == boot && blocks.contains($0.one.block.seq) }
        passed += before - pages.count
        try await tell()
    }

    /// Tells the glasses up to where everything is done. They erase a sixty-fourth part of what they are asked at a time, so
    /// they are told once for each.
    private func tell() async throws {
        let below = pages.first?.place ?? at
        guard passed > 0, below > 0 else { return }
        let ask = GlassesBackup.Ask(k: 28, j: "{\"c\":\(below),\"off\":0,\"ack\":\(below)}")
        for _ in 0..<(passed / 63 + 2) {
            guard let answer = try await session.storage([ask]).first else { throw RNLink.Failure("The glasses did not answer.") }
            switch GlassesStorage.Acked((try? JSONSerialization.jsonObject(with: answer.json)) as? [String: Any]) {
            // They may not erase now: what is done stays noted here, and they are told again with the next look.
            case .refused: return
            case .taken(left: false):
                passed = 0
                return
            case .taken(left: true), .unsaid: break
            }
        }
        passed = 0
    }

    /// One more page, or the end.
    private func read() async throws {
        func word(_ object: [String: Any], _ name: String) -> UInt32 { (object[name] as? Int).flatMap { UInt32(exactly: $0) } ?? 0 }
        for turn in 0..<4 {
            try Task.checkCancellation()
            if turn > 0 { try await Task.sleep(for: .milliseconds(200)) }
            let now = rules.wall()
            // Where the oldest is has to be asked before its pieces can be.
            let offs = at == 0 ? [0] : GlassesStorage.pieces
            let asks = offs.enumerated().map { index, off in
                GlassesBackup.Ask(k: 28, j: "{\"c\":\(at),\"off\":\(off)" + (index == 0 ? ",\"ws\":\(now / 1000),\"wm\":\(now % 1000)" : "") + "}")
            }
            let answers = try await session.storage(asks).filter { $0.kind == 28 }.compactMap { answer -> ([String: Any], Data)? in
                guard let object = try? JSONSerialization.jsonObject(with: answer.json) as? [String: Any], (object["ok"] as? Int) == 1 else { return nil }
                return (object, answer.data)
            }
            // Busy with something else, or a piece was lost on the way.
            guard answers.count == asks.count, let head = answers.first?.0 else { continue }
            let here = word(head, "c"), next = word(head, "next")
            if here == 0 {
                // Nothing at or after `at`, or a run of pages that are gone: on from `next`.
                if next == 0 || next == at { ended = true } else { at = next }
                return
            }
            if here != at {
                at = here
                return
            }
            var page = Data()
            for (object, data) in answers where word(object, "c") == at && Int(word(object, "off")) == page.count && Int(word(object, "size")) == data.count { page.append(data) }
            if page.count != GlassesAudio.blockBytes, turn < 3 { continue }
            let place = at
            at = next != 0 ? next : at + 1
            ended = next == 0
            // A page torn by a power cut fails the block's own check and is passed over.
            guard page.count == GlassesAudio.blockBytes, let block = GlassesAudio.Block(page), try !rules.done(block.boot, block.seq) else {
                passed += 1
                return
            }
            let known = word(head, "w"), own = rules.offset(block.boot)
            let began = rules.began(block, own ?? (known == 0 ? nil : Int64(known) * 1000 + Int64(word(head, "wm"))))
            if await rules.leavesOut(block, began) {
                passed += 1
            } else {
                pages.append(Page(one: KeptBlock(block, began: began), sure: own != nil || (head["sure"] as? Int) == 1, place: place))
            }
            return
        }
        throw RNLink.Failure("The glasses did not answer.")
    }
}

/// Older blocks that came with the live ones and are on the phone's disk already. A file goes when its text is saved.
struct KeptOnPhone: Sendable {
    let store: GlassesAudio.Store
    let rules: KeptRules

    func next() async throws -> KeptPiece? {
        let files = store.waiting()
        let memory = store.memory
        func zero(_ boot: UInt32) -> Int64? { memory.offsets[GlassesAudio.Store.key(boot)] ?? GlassesStorage.offset(of: boot, in: store.folder) }
        // The number of a start says nothing about when it was.
        let boots = Set(files.map(\.boot)).sorted { (zero($0) ?? 0, $0) < (zero($1) ?? 0, $1) }
        for boot in boots {
            var blocks: [KeptBlock] = []
            for file in files where file.boot == boot {
                guard try !rules.done(boot, file.seq), let block = store.block(file) else {
                    // Done, or damaged: there is nothing more to be had from it.
                    try? FileManager.default.removeItem(at: file.url)
                    continue
                }
                let began = rules.began(block, zero(boot))
                if await rules.leavesOut(block, began) {
                    try? FileManager.default.removeItem(at: file.url)
                    continue
                }
                blocks.append(KeptBlock(block, began: began))
                if let count = GlassesAudio.stretch(blocks, ended: false) { return GlassesAudio.kept(blocks.prefix(count), sure: true) }
            }
            if !blocks.isEmpty { return GlassesAudio.kept(blocks[...], sure: true) }
        }
        return nil
    }

    func letGo(_ boot: UInt32, _ blocks: ClosedRange<UInt32>) {
        for file in store.waiting() where file.boot == boot && blocks.contains(file.seq) { try? FileManager.default.removeItem(at: file.url) }
    }
}

extension GlassesStorage {
    /// How many blocks of sound wait on the glasses, and how full their storage is, 0 to 1. Fetches nothing.
    static func amount(_ session: GlassesSession) async throws -> (blocks: Int, full: Double) {
        let answer = try await ask(session, kind: 25, json: "{}")
        let word = { (name: String) in answer[name] as? Int ?? 0 }
        // A place is a number that only grows, times 64, and a page from 1 to 63.
        let (first, end, used) = (word("first"), word("end"), word("used"))
        let pages = ((end >> 6) - (first >> 6)) * 63 + (end & 63) - (first & 63)
        return (max(0, min(pages, used * 63)), word("blocks") > 0 ? Double(used) / Double(word("blocks")) : 0)
    }
}

extension GlassesAudio.Store {
    /// Blocks of the last start the phone has had and has no more: they were heard as they came. The glasses may have kept
    /// them as well, when the link was lost before they were told. Read before the next connection forgets it.
    func heardLive() -> (boot: UInt32, runs: [ClosedRange<UInt32>])? {
        let memory = memory
        let key = GlassesAudio.Store.key(memory.boot)
        var here: Set<UInt32> = []
        // What is put aside for the relay is neither heard nor waiting here: it counts as had.
        for file in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] where ["live", "blk"].contains(file.pathExtension) {
            let parts = file.deletingPathExtension().lastPathComponent.split(separator: "-")
            if parts.count == 2, parts[0] == key, let seq = UInt32(parts[1]) { here.insert(seq) }
        }
        var runs: [ClosedRange<UInt32>] = []
        for run in memory.have.runs where run[0] < run[1] {
            var from = run[0]
            for seq in here.sorted() where seq >= run[0] && seq < run[1] {
                if from < seq { runs.append(from...(seq - 1)) }
                from = seq + 1
            }
            if from < run[1] { runs.append(from...(run[1] - 1)) }
        }
        return runs.isEmpty ? nil : (memory.boot, runs)
    }
}
