import Foundation

/// Sentences on the phone's disk until the relay has them: one file each, a line that says what it
/// is and then its sound, packed.
@MainActor
final class SentenceShelf {
    struct Kept: Codable, Equatable, Sendable {
        /// The name the relay knows it by, so that one sent twice is kept once.
        let id: String
        /// When it began.
        let at: Date
        /// Only people with a name were to be kept when it was said.
        let known: Bool
        /// Where in it the wearer was speaking (`GlassesAudio.ownQuery`).
        let own: String?
    }

    /// About seven hours of speech.
    nonisolated static let room = 200 << 20

    let folder: URL
    private let room: Int
    /// The names of the files, oldest first, and their sizes. A name begins with the time, so the order is by it.
    private var files: [(name: String, size: Int)] = []

    init(folder: URL, room: Int = SentenceShelf.room) {
        self.folder = folder
        self.room = room
        let found = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        files = found.filter { $0.pathExtension == "said" }
            .map { ($0.lastPathComponent, (try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
            .sorted { $0.name < $1.name }
    }

    var count: Int { files.count }
    var bytes: Int { files.reduce(0) { $0 + $1.size } }
    var ids: [String] { files.map { Self.id($0.name) } }

    private static func id(_ name: String) -> String { String(name.dropLast(5).drop { $0 != "_" }.dropFirst()) }

    /// Writes one down. False when there is no room for it, or no writing: what is there already
    /// stays, for it was said first and nothing else has it.
    func add(_ kept: Kept, _ sound: Data) -> Bool {
        guard let line = try? JSONEncoder().encode(kept), bytes + line.count + 1 + sound.count <= room else { return false }
        let name = String(format: "%013lld_%@.said", Int64(kept.at.timeIntervalSince1970 * 1000), kept.id)
        do {
            try KeptFolder.make(folder)
            try (line + [0x0A] + sound).write(to: folder.appendingPathComponent(name), options: KeptFolder.writing)
        } catch {
            return false
        }
        let at = files.firstIndex { $0.name > name } ?? files.count
        files.insert((name, line.count + 1 + sound.count), at: at)
        return true
    }

    /// The oldest one whose id is not among `busy`. A file that cannot be read is let go.
    func oldest(but busy: Set<String> = []) -> (kept: Kept, sound: Data)? {
        while let file = files.first(where: { !busy.contains(Self.id($0.name)) }) {
            if let data = try? Data(contentsOf: folder.appendingPathComponent(file.name)), let end = data.firstIndex(of: 0x0A),
               let kept = try? JSONDecoder().decode(Kept.self, from: data[..<end]) {
                return (kept, Data(data[(end + 1)...]))
            }
            remove(Self.id(file.name))
        }
        return nil
    }

    func remove(_ id: String) {
        guard let at = files.firstIndex(where: { Self.id($0.name) == id }) else { return }
        try? FileManager.default.removeItem(at: folder.appendingPathComponent(files.remove(at: at).name))
    }

    func clear() {
        for file in files { try? FileManager.default.removeItem(at: folder.appendingPathComponent(file.name)) }
        files = []
    }
}

/// Sees to it that what was said reaches the relay, however long the relay is away. A sentence is
/// on disk before it is sent and leaves it when the relay has answered for it. While the relay does
/// not answer nothing is sent live; what is kept is tried again, the oldest first, more and more
/// seldom, and goes to the day's transcript at the time it was said.
@MainActor
final class SentenceKeeper {
    enum Said: Equatable { case away, back, full }
    /// What became of one sent from the disk.
    enum Outcome: Equatable { case taken, notNow }

    private let shelf: SentenceShelf
    private let send: @MainActor (SentenceShelf.Kept, Data) async throws -> Outcome
    private let say: @MainActor (Said) -> Void
    private let pause: @MainActor (Double) async -> Void
    /// Those being sent live now: the disk's turn is not theirs yet.
    private var flying: Set<String> = []
    private var misses = 0
    private(set) var away = false
    private var full = false
    private var work: Task<Void, Never>?
    private var rest: Task<Void, Never>?
    private var waits = 0

    /// Seconds before the relay is tried again, and again.
    nonisolated static let waiting: [Double] = [3, 10, 30, 60]
    /// Two misses running: one can be a moment without a network.
    nonisolated static let enough = 2

    init(shelf: SentenceShelf, pause: @escaping @MainActor (Double) async -> Void = { try? await Task.sleep(for: .seconds($0)) },
         send: @escaping @MainActor (SentenceShelf.Kept, Data) async throws -> Outcome, say: @escaping @MainActor (Said) -> Void) {
        self.shelf = shelf
        self.pause = pause
        self.send = send
        self.say = say
        if shelf.count > 0 { start() }
    }

    var count: Int { shelf.count }

    /// Writes a sentence down. Returns whether it is to be sent live as well, which it is not while
    /// the relay is away and it is safe here.
    func keep(_ kept: SentenceShelf.Kept, _ sound: Data) -> Bool {
        guard shelf.add(kept, sound) else {
            if !full, away {
                full = true
                say(.full)
            }
            return true
        }
        if away {
            start()
            return false
        }
        flying.insert(kept.id)
        return true
    }

    /// The relay answered for one, taking it or refusing it for good.
    func answered(_ id: String) {
        flying.remove(id)
        shelf.remove(id)
        reached()
        if shelf.count > flying.count { start() }
    }

    /// The relay did not answer. It stays, and goes again.
    func missed(_ id: String) {
        flying.remove(id)
        miss()
        start()
    }

    /// It was not sent, or called off, for a reason of Lens's own: it goes from the disk.
    func later(_ id: String) {
        flying.remove(id)
        start()
    }

    /// The wearer switched listening off: nothing of it is sent or kept.
    func forget() {
        work?.cancel()
        rest?.cancel()
        work = nil
        shelf.clear()
        flying = []
        misses = 0
        full = false
        if away {
            away = false
            say(.back)
        }
    }

    private func miss() {
        misses += 1
        guard misses >= Self.enough, !away else { return }
        away = true
        say(.away)
    }

    private func reached() {
        misses = 0
        waits = 0
        full = false
        guard away else { return }
        away = false
        say(.back)
    }

    private func start() {
        guard work == nil else { return }
        work = Task { [weak self] in
            await self?.empty()
        }
    }

    /// Sends what is on the disk until nothing is, but for what is being sent live.
    private func empty() async {
        while !Task.isCancelled, let (kept, sound) = shelf.oldest(but: flying) {
            do {
                switch try await send(kept, sound) {
                case .taken:
                    guard !Task.isCancelled else { return }
                    shelf.remove(kept.id)
                    reached()
                    continue
                case .notNow:
                    break
                }
            } catch {
                guard !Task.isCancelled else { return }
                if !RelayCall.calledOff(error) {
                    if RelayCall.hopeless(error) {
                        // Refused for good: there is no use in asking again.
                        shelf.remove(kept.id)
                        reached()
                        continue
                    }
                    miss()
                }
            }
            let seconds = Self.waiting[min(waits, Self.waiting.count - 1)]
            waits += 1
            let rest = Task { await pause(seconds) }
            self.rest = rest
            await rest.value
        }
        if !Task.isCancelled { work = nil }
    }
}
