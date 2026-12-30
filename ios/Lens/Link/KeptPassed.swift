import Foundation

/// Which blocks of the glasses' sound this phone has taken charge of, for each start of the glasses: heard as they came,
/// fetched from the glasses' storage, or turned into text. It is on the phone's disk, so it outlives Lens, and the glasses can
/// offer such a block again (they erase nothing in their first 75 seconds) without it being used twice.
struct KeptPassed: Codable, Sendable, Equatable {
    struct Start: Codable, Sendable, Equatable {
        /// `GlassesAudio.Store.key`. The glasses make a new number at random each time they start.
        var key: String
        var have = GlassesAudio.Have()
    }

    /// The one used last is last.
    private(set) var starts: [Start] = []
    /// More starts than the glasses can hold sound of in any ordinary use.
    static let most = 64

    func contains(_ boot: UInt32, _ seq: UInt32) -> Bool {
        let key = GlassesAudio.Store.key(boot)
        return starts.first { $0.key == key }?.have.contains(seq) ?? false
    }

    mutating func insert(_ boot: UInt32, _ runs: [ClosedRange<UInt32>]) {
        let key = GlassesAudio.Store.key(boot)
        var start = starts.first { $0.key == key } ?? Start(key: key)
        for run in runs { start.have.insert(run) }
        starts.removeAll { $0.key == key }
        starts.append(start)
        if starts.count > Self.most { starts.removeFirst(starts.count - Self.most) }
    }
}

extension GlassesAudio.Have {
    /// A whole run at once.
    mutating func insert(_ run: ClosedRange<UInt32>) {
        var seq = firstMissing(from: run.lowerBound)
        while seq <= run.upperBound {
            insert(seq)
            seq = firstMissing(from: seq)
        }
    }
}

extension GlassesAudio.Store {
    /// The live reader, the fetch and the work without a relay write here, each from its own task.
    private static let passing = NSLock()
    private var passedFile: URL { folder.appendingPathComponent("passed.json") }

    var passed: KeptPassed {
        (try? Data(contentsOf: passedFile)).flatMap { try? JSONDecoder().decode(KeptPassed.self, from: $0) } ?? KeptPassed()
    }

    /// Note that these blocks are the phone's now. Only once they are on its disk, or were used.
    func pass(_ boot: UInt32, _ runs: [ClosedRange<UInt32>]) {
        Self.passing.withLock {
            let before = passed
            var now = before
            now.insert(boot, runs)
            guard now != before, let data = try? JSONEncoder().encode(now) else { return }
            try? data.write(to: passedFile, options: KeptFolder.writing)
        }
    }

    /// What came as live sound over the last connection. The glasses may have kept it as well, when the link was lost before
    /// they were told. To be called before the next connection forgets it.
    func passLive() {
        let memory = memory
        let runs = memory.have.runs.filter { $0[0] < $0[1] }.map { $0[0]...($0[1] - 1) }
        if !runs.isEmpty { pass(memory.boot, runs) }
    }
}

extension GlassesStorage {
    /// What the glasses said to "I have the sound up to here".
    enum Acked: Sendable, Equatable {
        /// Not now: they may not write to their storage. The sound is still there.
        case refused
        /// Taken; `left`: there is more to erase, a piece with each time it is said.
        case taken(left: Bool)
        /// Nothing said of it: a firmware from before it was.
        case unsaid

        init(_ answer: [String: Any]?) {
            switch answer?["acked"] as? Int {
            case 0: self = .refused
            case .some: self = .taken(left: (answer?["left"] as? Int) == 1)
            case nil: self = .unsaid
            }
        }
    }

    /// One fetch of what the glasses had kept.
    struct Drained: Sendable, Equatable {
        /// Blocks that are new to this phone, now on its disk.
        var blocks = 0
        /// Blocks the glasses offered again.
        var again = 0
        /// Up to where the phone has everything, when the glasses would not take that yet.
        var owed: UInt32?
    }

    /// Tell the glasses that the phone has everything below `below`, until it is erased. Returns whether they took it.
    static func tell(_ session: GlassesSession, below: UInt32) async throws -> Acked {
        var said = Acked.unsaid
        for _ in 0..<700 {
            said = Acked(try await ask(session, kind: 28, json: "{\"c\":\(below),\"off\":0,\"ack\":\(below)}"))
            guard said == .taken(left: true) else { break }
        }
        return said
    }

    /// Fetches again and again while a connection lasts, `rest` apart. A fetch that fails is tried again, later each time up to
    /// ten times `rest`; before, one failure ended fetching until the next connection. `going` is asked before each.
    @MainActor static func keepFetching(
        rest: Duration = .seconds(60), going: @MainActor () async -> Bool,
        fetch: @MainActor (_ owed: UInt32?) async throws -> Drained, note: @MainActor (String) -> Void, came: @MainActor (Int) async -> Void
    ) async {
        var owed: UInt32?
        var failed = 0
        while !Task.isCancelled, await going() {
            do {
                let got = try await fetch(owed)
                if failed > 0 { note("fetching what the glasses kept works again") }
                failed = 0
                if got.again > 0 { note("the glasses offered \(got.again) blocks this phone has had; they were not used again") }
                if got.owed != nil, owed == nil { note("the glasses cannot erase what they kept yet; told again in a minute") }
                owed = got.owed
                if got.blocks > 0 { await came(got.blocks) }
            } catch {
                guard !Task.isCancelled, await going() else { return }
                failed += 1
                if failed == 1 { note("what the glasses kept could not be fetched (\(error.localizedDescription)); tried again in a minute") }
            }
            try? await Task.sleep(for: rest * min(1 << min(max(failed - 1, 0), 4), 10))
        }
    }
}
