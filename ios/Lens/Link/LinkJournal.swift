import Foundation

/// The last few times the link to the glasses ended, and why, as this phone saw it. The glasses'
/// own log says who hung up; this says what the phone thought had happened.
enum LinkJournal {
    static let keeper = JournalKeeper()

    /// Hands new lines to the desktop and returns the number of the next line it wants, or nil when
    /// it could not be reached; set by the app, absent in tests.
    static func deliver(_ way: @escaping @Sendable (JournalBatch) async -> Int?) { keeper.deliver(way) }

    /// Keep the journal in this file as well, and take up what the last run of Lens left there:
    /// what happened before Lens was ended can then still be read. Before the phone was first unlocked
    /// the file cannot be opened; called again after that, it takes in what was noted meanwhile.
    static func keep(at url: URL) { keeper.keep(at: url) }

    /// `soon`: something went wrong, or somebody is waiting to read it, so it goes to the desktop in a
    /// moment. The rest goes a batch at a time.
    static func note(_ text: String, soon: Bool = false) { keeper.note(text, soon: soon) }
}

/// Lines for the desktop, each numbered since the journal was begun.
struct JournalBatch: Sendable, Equatable {
    /// Which journal the numbers belong to: a name made up once.
    let journal: String
    let from: Int
    let lines: [String]
    /// All that is held, for a desktop that knows of no numbers and replaces what it has.
    let whole: String
    var text: String { lines.joined(separator: "\n") + "\n" }
}

final class JournalKeeper: @unchecked Sendable {
    /// Lines held on the phone, and how many of them are taken up by the next run.
    static let most = 300, carried = 200

    private let lock = NSLock()
    private let soon: Duration, batch: Duration
    private var name = JournalKeeper.newName()
    private var lines: [String] = []
    /// The number of `lines[0]`, and of the first line the desktop has not said it has.
    private var first = 0, confirmed = 0
    /// The file it is written to, when the app asked for that, and where.
    private var file: FileHandle?
    private var place: URL?
    private var way: (@Sendable (JournalBatch) async -> Int?)?
    private var sending = false
    /// Somebody wants the lines that came while a batch was on its way.
    private var again = false
    /// When the next batch goes, and what waits for that.
    private var due: ContinuousClock.Instant?
    private var waiting: Task<Void, Never>?

    init(soon: Duration = .seconds(2), batch: Duration = .seconds(15 * 60)) {
        (self.soon, self.batch) = (soon, batch)
    }

    private static func newName() -> String { String(format: "%016llx", UInt64.random(in: .min ... .max)) }

    func deliver(_ way: @escaping @Sendable (JournalBatch) async -> Int?) { lock.withLock { self.way = way } }

    // MARK: The file. Its first line is the journal's name and the number of the line after it.

    private static func sent(_ url: URL) -> URL { url.appendingPathExtension("sent") }

    func keep(at url: URL) {
        lock.withLock {
            guard file == nil else { return }
            place = url
            var old = (try? String(contentsOf: url, encoding: .utf8))?.split(separator: "\n").map(String.init) ?? []
            var name = name, start = 0, confirmed = 0
            if let head = old.first?.split(separator: " "), head.count == 3, head[0] == "#journal", let number = Int(head[2]) {
                old.removeFirst()
                (name, start) = (String(head[1]), number)
                let said = (try? String(contentsOf: Self.sent(url), encoding: .utf8))?.split(separator: " ")
                if let said, said.count == 2, said[0] == head[1], let number = Int(said[1]) { confirmed = number }
            } else {
                // From a Lens that sent the whole journal each time: the desktop has it.
                confirmed = old.count
            }
            start += max(0, old.count - Self.carried)
            let all = Array(old.suffix(Self.carried)) + lines
            guard (try? Data((["#journal \(name) \(start)"] + all).joined(separator: "\n").appending("\n").utf8).write(to: url, options: .atomic)) != nil,
                  let handle = try? FileHandle(forWritingTo: url) else { return }
            _ = try? handle.seekToEnd()
            file = handle
            (self.name, first, self.confirmed, lines) = (name, start, confirmed, all)
        }
    }

    // MARK: Lines

    func note(_ text: String, soon hurry: Bool = false) {
        let stamp = Date().formatted(.dateTime.month(.abbreviated).day().hour().minute().second())
        // One line each, whatever is in it: they are counted.
        let line = "\(stamp) \(text.split(whereSeparator: \.isNewline).joined(separator: " / "))"
        lock.withLock {
            lines.append(line)
            try? file?.write(contentsOf: Data((line + "\n").utf8))
            if lines.count > Self.most {
                first += lines.count - Self.most
                lines.removeFirst(lines.count - Self.most)
            }
            plan(hurry ? soon : nil)
        }
    }

    /// With the lock held: a batch goes `batch` after its first line, or after the last try; sooner when asked.
    private func plan(_ hurry: Duration?) {
        guard way != nil else { return }
        let at = ContinuousClock.now + (hurry ?? batch)
        if let due, due <= at { return }
        due = at
        waiting?.cancel()
        waiting = Task { [weak self] in
            try? await Task.sleep(until: at, clock: .continuous)
            if !Task.isCancelled { await self?.send() }
        }
    }

    private func send() async {
        let next = lock.withLock { () -> (JournalBatch, @Sendable (JournalBatch) async -> Int?)? in
            due = nil
            // One at a time; and not under a name that is only for now, before the file could be read.
            again = sending
            guard !sending, let way, place == nil || file != nil else { return nil }
            let from = max(first, confirmed)
            guard from < first + lines.count else { return nil }
            sending = true
            return (JournalBatch(journal: name, from: from, lines: Array(lines[(from - first)...]), whole: lines.joined(separator: "\n") + "\n"), way)
        }
        guard let (batch, way) = next else { return }
        let answer = await way(batch)
        lock.withLock {
            sending = false
            let end = first + lines.count
            if let answer, answer > confirmed {
                confirmed = min(answer, end)
                if let place { try? Data("\(name) \(confirmed)".utf8).write(to: Self.sent(place), options: .atomic) }
            }
            // What was noted meanwhile, or did not arrive, goes with the next batch.
            if confirmed < end { plan(again && answer != nil ? soon : nil) }
            again = false
        }
    }
}
