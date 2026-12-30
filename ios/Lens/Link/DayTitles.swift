import Foundation

/// The titles from Reminders and the calendar that Lens has to remember: which to-do of the relay is which reminder, and
/// which entries had their card before the meeting. A file of its own, as the settings of an app are in every iPhone backup.
@MainActor
final class DayTitles {
    nonisolated static let name = "day-titles"
    static let shared = DayTitles(folder: KeptFolder.base.appendingPathComponent(name, isDirectory: true))
    /// Where an older Lens had them, among its settings.
    nonisolated static let oldLedger = "dayRelayLedger", oldPrepped = "aheadPrepped"

    struct Kept: Codable, Equatable, Sendable {
        var ledger = RelayTodos.Ledger()
        /// The last ones, the newest at the end.
        var prepped: [String] = []
    }

    private let file: URL
    private let defaults: UserDefaults
    private var held: Kept?

    init(folder: URL, defaults: UserDefaults = .standard) {
        file = folder.appendingPathComponent("titles.json")
        self.defaults = defaults
    }

    /// Throws while the file is there and cannot be read, before the phone was first unlocked: then nothing is written over it.
    func now() throws -> Kept {
        if let held { return held }
        let there = FileManager.default.fileExists(atPath: file.path)
        var kept = Kept()
        if there {
            let data = try Data(contentsOf: file)
            kept = (try? JSONDecoder().decode(Kept.self, from: data)) ?? Kept()
        }
        let ledger = defaults.data(forKey: Self.oldLedger), prepped = defaults.stringArray(forKey: Self.oldPrepped)
        if ledger != nil || prepped != nil {
            let old = ledger.flatMap { try? JSONDecoder().decode(RelayTodos.Ledger.self, from: $0) } ?? .init()
            kept.ledger.links.merge(old.links) { here, _ in here }
            kept.prepped = (prepped ?? []).filter { !kept.prepped.contains($0) } + kept.prepped
            // Not written: they stay where they were, and are moved at the next start.
            try? write(kept)
        } else if !there {
            return kept
        }
        held = kept
        return kept
    }

    func change(_ how: (inout Kept) -> Void) throws {
        let before = try now()
        var kept = before
        how(&kept)
        guard kept != before else { return }
        // Known while Lens runs even when it cannot be written.
        held = kept
        try write(kept)
    }

    private func write(_ kept: Kept) throws {
        try KeptFolder.make(file.deletingLastPathComponent())
        try JSONEncoder().encode(kept).write(to: file, options: KeptFolder.writing)
        for key in [Self.oldLedger, Self.oldPrepped] { defaults.removeObject(forKey: key) }
    }
}
