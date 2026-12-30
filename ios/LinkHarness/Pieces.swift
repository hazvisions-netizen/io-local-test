import Foundation

/// The pieces of a meeting on their way to the relay: what is kept, what is let go, in which order.
@MainActor func pieceTests() async {
    /// A queue with `count` pieces on disk; each holds its own number.
    func filled(_ count: Int, in folder: URL) throws -> PieceQueue {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let queue = PieceQueue()
        for seq in 0..<count {
            let url = folder.appendingPathComponent("\(seq).wav")
            try Data([UInt8(seq)]).write(to: url)
            queue.add(url, seq: seq)
        }
        return queue
    }
    func files(_ folder: URL) -> Int { (try? FileManager.default.contentsOfDirectory(atPath: folder.path).count) ?? 0 }
    func place() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("lens-pieces-\(UUID().uuidString)") }

    /// Sends the queue to a relay that answers each try as `answer` does: it takes the piece, or throws.
    @MainActor final class Desk {
        var tries: [Int] = [], taken: [Int] = [], kept: [Bool] = [], left = -1, pauses = 0
        func run(_ queue: PieceQueue, finishing: Bool = false, _ answer: @MainActor (_ seq: Int, _ nth: Int) throws -> Void) async throws {
            var wrong = false
            await queue.send(
                finishing: { finishing },
                upload: { audio, seq in
                    self.tries.append(seq)
                    if audio != Data([UInt8(seq)]) { wrong = true }
                    try answer(seq, self.tries.count)
                    return seq
                },
                pause: { self.pauses += 1 },
                taken: { self.taken.append($0) },
                failed: { _, kept in self.kept.append(kept) },
                counted: { self.left = $0 })
            try expect(!wrong, "a piece went under another's number")
        }
    }

    await test("a piece of a meeting whose upload was called off is kept and goes again, however often") {
        for error in [CancellationError(), URLError(.cancelled)] as [any Error] {
            for times in [1, 20] {
                let folder = place()
                defer { try? FileManager.default.removeItem(at: folder) }
                let queue = try filled(2, in: folder), desk = Desk()
                try await desk.run(queue) { _, nth in if nth <= times { throw error } }
                try expect(desk.taken == [0, 1] && desk.left == 0 && files(folder) == 0, "called off \(times) times: taken \(desk.taken)")
                try expect(desk.tries == Array(repeating: 0, count: times + 1) + [1] && desk.pauses == times, "tries \(desk.tries)")
                try expect(desk.kept == Array(repeating: true, count: times), "said to be lost")
            }
        }
    }

    await test("a piece the relay refuses for good is let go, once, and the next one goes") {
        let folder = place()
        defer { try? FileManager.default.removeItem(at: folder) }
        let queue = try filled(3, in: folder), desk = Desk()
        try await desk.run(queue) { seq, _ in if seq == 1 { throw RelayError.server(400, "That is not a sound file.") } }
        try expect(desk.tries == [0, 1, 2] && desk.taken == [0, 2] && desk.kept == [false], "\(desk.tries), \(desk.taken), \(desk.kept)")
        try expect(desk.pauses == 0 && desk.left == 0 && files(folder) == 0, "something was left")
    }

    await test("while the relay is down the pieces of a meeting wait, and then go in order") {
        for error in [RelayError.unreachable, .server(502, ""), .server(503, "")] {
            let folder = place()
            defer { try? FileManager.default.removeItem(at: folder) }
            let queue = try filled(4, in: folder), desk = Desk()
            // Down for about ten minutes: a try every five seconds.
            try await desk.run(queue) { _, nth in if nth <= 120 { throw error } }
            try expect(desk.taken == [0, 1, 2, 3] && !desk.kept.contains(false) && desk.left == 0, "taken \(desk.taken)")
        }
    }

    await test("at the end of a meeting a relay that is down is tried twice, and what is left is counted, then let go") {
        let folder = place()
        defer { try? FileManager.default.removeItem(at: folder) }
        let queue = try filled(3, in: folder), desk = Desk()
        try await desk.run(queue, finishing: true) { _, _ in throw RelayError.unreachable }
        try expect(desk.tries == [0, 0] && desk.left == 3 && files(folder) == 3 && queue.pieces.map(\.seq) == [0, 1, 2], "\(desk.tries), \(desk.left) left")
        queue.discard()
        try expect(queue.pieces.isEmpty && files(folder) == 0, "files left behind")
    }

    await test("the pieces of a meeting that iOS ended are sent at the next start, in order, at their times, and then written up") {
        let folder = place(), start = Date().addingTimeInterval(-3600)
        defer { try? FileManager.default.removeItem(at: folder) }
        let sound = GlassesAudio.wav([Int16](repeating: 900, count: 16_000 * 15))
        do {
            // Three pieces, and Lens is gone. The first was numbered 9: order is by number, not by letters.
            let shelf = PieceShelf(folder: folder)
            for seq in [10, 9, 100] { _ = try shelf.add(sound, meeting: "20260105-101500-ab12", seq: seq, at: start.addingTimeInterval(Double(seq) * 15)) }
            shelf.end("20260105-111500-cd34", at: start)
        }
        let shelf = PieceShelf(folder: folder)
        try expect(shelf.meetings() == ["20260105-101500-ab12", "20260105-111500-cd34"], "\(shelf.meetings())")
        try expect(try folder.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true, "it is in the backup")
        var up = false, sent: [Int] = [], ended: [String: Date] = [:], wrong = false
        func send(but current: String? = nil) async -> Bool {
            await shelf.sendLeft(but: { current }, upload: { data, _, seq, at in
                if seq == 10, !up { throw RelayError.unreachable }
                if data.count > sound.count / 3 || abs(at.timeIntervalSince(start) - Double(seq) * 15) > 0.01 { wrong = true }
                sent.append(seq)
            }, finish: { meeting, at in ended[meeting] = at })
        }
        // Not the one being recorded, whose pieces are on their way already.
        try expect(await send(but: "20260105-101500-ab12"), "the other")
        try expect(sent.isEmpty && ended.keys.sorted() == ["20260105-111500-cd34"], "\(sent) \(ended)")
        try expect(await send() == false && sent == [9] && shelf.pieces("20260105-101500-ab12").map(\.seq) == [10, 100], "the relay goes: \(sent)")
        up = true
        try expect(await send() && sent == [9, 10, 100] && !wrong, "\(sent), wrong \(wrong)")
        // It ended with the last thing said, not when it was sent.
        let end = ended["20260105-101500-ab12"] ?? .distantPast
        try expect(abs(end.timeIntervalSince(start) - 1515) < 1, "ended \(end.timeIntervalSince(start)) s after its start")
        try expect(shelf.meetings().isEmpty && files(folder) == 0, "something is left on the phone")
    }

    await test("a piece or a meeting the relay does not know any more is let go, and one that turns the phone away loses nothing") {
        let folder = place()
        defer { try? FileManager.default.removeItem(at: folder) }
        let shelf = PieceShelf(folder: folder), sound = GlassesAudio.wav([Int16](repeating: 900, count: 16_000))
        _ = try shelf.add(sound, meeting: "one", seq: 0, at: Date())
        try expect(await shelf.sendLeft(but: { nil }, upload: { _, _, _, _ in throw RelayError.server(403, "") }, finish: { _, _ in }) == false, "refused for now")
        try expect(shelf.pieces("one").count == 1, "lost")
        try expect(await shelf.sendLeft(but: { nil }, upload: { _, _, _, _ in throw RelayError.server(404, "") }, finish: { _, _ in throw RelayError.server(404, "") }), "gone")
        try expect(shelf.meetings().isEmpty, "it would be tried for ever")
        // No name leads out of the folder.
        for bad in ["", "..", "../x", "a/b"] {
            do {
                _ = try shelf.add(sound, meeting: bad, seq: 0, at: Date())
                throw Failed(message: "\(bad) was taken for a meeting")
            } catch is CocoaError {}
        }
    }
}
