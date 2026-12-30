import Foundation

/// The settings Lens puts back at a connection, when the glasses' firmware has more of them or fewer than the one they were
/// saved from. The record is two bytes that say what it is, then a byte for each setting; a newer firmware only adds at the
/// end (`SettingsSync` in the firmware). So the bytes both know mean the same thing.
enum SavedSettings {
    static let head = 2

    /// What to write to glasses that now say `current`: their own record, with what was saved in the part both know.
    /// Nil when that changes nothing, or when either is not such a record.
    static func restored(_ saved: Data, onto current: Data) -> Data? {
        let (old, now) = ([UInt8](saved), [UInt8](current))
        guard now.count > head, old.count > head, old[..<head] == now[..<head] else { return nil }
        let both = min(old.count, now.count)
        let made = old[..<both] + now[both...]
        return Array(made) == now ? nil : Data(made)
    }

    /// What to save after a change was made on glasses that answered `back`: a setting that only a newer firmware has, saved
    /// earlier, is kept for when that firmware is back.
    static func kept(_ back: Data, over saved: Data?) -> Data {
        guard let saved, saved.count > back.count, saved.prefix(head) == back.prefix(head) else { return back }
        return back + saved.dropFirst(back.count)
    }
}
