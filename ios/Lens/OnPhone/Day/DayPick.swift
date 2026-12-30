import Foundation

/// Which reminder lists, or which calendars, the wearer chose. iOS can give a list a new identifier when an account syncs
/// afresh, so the name and the account are kept with it, and it is found again by those.
struct DayPick: Codable, Sendable, Equatable {
    struct Item: Codable, Sendable, Hashable, Identifiable {
        var id: String
        var name: String
        var account: String
    }

    var items: [Item] = []

    /// Those of `there` that are meant, and the names of those that are there no more.
    func found(in there: [Item]) -> (ids: Set<String>, missing: [String]) {
        var ids: Set<String> = [], missing: [String] = []
        for item in items {
            if let at = Self.find(item, in: there) { ids.insert(at.id) } else { missing.append(item.name) }
        }
        return (ids, missing)
    }

    static func find(_ item: Item, in there: [Item]) -> Item? {
        if let same = there.first(where: { $0.id == item.id }) { return same }
        // Only when there is no doubt: two lists of one name in one account are not guessed between.
        let named = there.filter { $0.name == item.name && $0.account == item.account }
        return named.count == 1 ? named[0] : nil
    }

    func has(_ item: Item, in there: [Item]) -> Bool { found(in: there).ids.contains(item.id) }

    mutating func set(_ item: Item, _ on: Bool, in there: [Item]) {
        items.removeAll { Self.find($0, in: there)?.id == item.id }
        if on { items.append(item) }
    }

    static func read(_ key: String, in defaults: UserDefaults = .standard) -> DayPick? {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(DayPick.self, from: $0) }
    }
    func save(_ key: String, in defaults: UserDefaults = .standard) {
        defaults.set(try? JSONEncoder().encode(self), forKey: key)
    }
}
