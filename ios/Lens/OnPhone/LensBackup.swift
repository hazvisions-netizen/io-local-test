import CommonCrypto
import CryptoKit
import Foundation

/// A backup with no relay: one file, locked with a passphrase, that the wearer puts where they like in Files. It holds what Lens would
/// lose with this phone: its settings, the dashboards made in it, the text that was kept and what was written up of it; and, where the
/// wearer wants it, the parts of the glasses' storage that exist nowhere else.
///
/// Not in it: AI keys, which stay in the keychain, sound, which is not kept, and the yes to listening, which is asked for anew.
///
/// Lens puts its own part back. The glasses' part it only keeps: writing it to glasses is not something Lens does.
struct LensBackup: Codable, Sendable, Equatable {
    struct Line: Codable, Sendable, Equatable {
        var at: Date
        var text: String
        var sure: Bool
        var late: Bool
        /// Taken for television, radio or a recording, or said by the wearer not to be: a `KeptText.Mark`, or nothing.
        var mark: Int64?
        /// Whether the wearer said it, where that is known.
        var own: Bool?
    }
    struct Glasses: Codable, Sendable, Equatable { var address: String; var firmware: String; var parts: [String: Data] }

    var version = 1
    var made: Date
    /// A property list of the settings in `names`.
    var settings = Data()
    var dashboards: [String: String] = [:]
    var lines: [Line] = []
    var days = DayStore.Kept()
    var glasses: Glasses?

    static func == (a: LensBackup, b: LensBackup) -> Bool {
        a.made == b.made && a.settings == b.settings && a.dashboards == b.dashboards && a.lines == b.lines && a.days == b.days && a.glasses == b.glasses
    }

    /// The settings that go along, by name, so that nothing gets in by itself: not which brain is used, no address of a relay, no
    /// yes to listening, no pause, nothing that belongs to a moment.
    static let names = [
        "onPhoneSetup", "onPhoneUsageCap", "translateFrom", "translateSayIt", "notifyApps", "notifyNotes", "notifyOn", "notifyOthers", "feedCalendar", "feedTravel", "feedWeather",
        "aheadBriefing", "aheadEvening", "aheadNudges", "aheadPrep", "assistantName", "wakePhrase", "wakePhraseTyped", "glassesConfirmBeforeSending", "liveNotes", "mirrorGrey",
        "navRecent", "compassKept",
    ]

    static func settings(of defaults: UserDefaults) -> Data {
        let all = names.reduce(into: [String: Any]()) { $0[$1] = defaults.object(forKey: $1) }
        return (try? PropertyListSerialization.data(fromPropertyList: all, format: .binary, options: 0)) ?? Data()
    }

    func putSettings(in defaults: UserDefaults) {
        guard let all = (try? PropertyListSerialization.propertyList(from: settings, format: nil)) as? [String: Any] else { return }
        for name in Self.names { if let value = all[name] { defaults.set(value, forKey: name) } }
    }

    /// Adds the lines that are not there yet, so a backup can be put back twice, or into a phone that has gone on listening.
    func putLines(in text: KeptText) throws {
        guard let first = lines.map(\.at).min(), let last = lines.map(\.at).max() else { return }
        struct Same: Hashable { let at: Int; let text: String }
        var there = Set(try text.lines(from: first - 1, to: last + 1, media: true).map { Same(at: Int(($0.at.timeIntervalSince1970 * 1000).rounded()), text: $0.text) })
        for line in lines where there.insert(Same(at: Int((line.at.timeIntervalSince1970 * 1000).rounded()), text: line.text)).inserted {
            try text.add(.init(at: line.at, text: line.text, sure: line.sure, late: line.late, mark: line.mark.flatMap(KeptText.Mark.init) ?? .none, own: line.own))
        }
    }

    func putDays(in store: DayStore) throws {
        try store.change { now in
            let had = Set(now.days.map(\.day))
            now.days += days.days.filter { !had.contains($0.day) }
            now.settled.merge(days.settled) { here, _ in here }
        }
    }

    // MARK: The file

    /// "LENSBK1", a line end; 16 bytes of salt; the rounds, 4 bytes, the low one first; then AES-256-GCM as CryptoKit writes it: nonce, text, tag.
    /// The key is PBKDF2 with SHA-256 of the passphrase in UTF-8, normalised (NFC). What stands before the text is sealed with it.
    private static let mark = Data("LENSBK1\n".utf8)
    static let rounds = 600_000
    static let shortest = 10

    struct Problem: LocalizedError, Equatable {
        let words: String
        var errorDescription: String? { words }
        static let short = Problem(words: "Use at least \(shortest) characters. Without the passphrase nobody can open the backup, you included.")
        static let foreign = Problem(words: "That is not a backup made by Lens.")
        static let locked = Problem(words: "That passphrase does not open it, or the file is damaged.")
        static let newer = Problem(words: "A newer Lens made this backup. Update Lens first.")
    }

    func sealed(_ passphrase: String, rounds: Int = LensBackup.rounds) throws -> Data {
        guard passphrase.count >= Self.shortest else { throw Problem.short }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let salt = SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) }
        var head = Self.mark + salt
        withUnsafeBytes(of: UInt32(rounds).littleEndian) { head.append(contentsOf: $0) }
        let box = try AES.GCM.seal(try encoder.encode(self), using: try Self.key(passphrase, salt, rounds), authenticating: head)
        guard let all = box.combined else { throw Problem.locked }
        return head + all
    }

    static func open(_ file: Data, _ passphrase: String) throws -> LensBackup {
        let file = Data(file), start = mark.count + 20
        guard file.count > start + 28, file.prefix(mark.count) == mark else { throw Problem.foreign }
        let rounds = file[(mark.count + 16)..<start].reversed().reduce(0) { $0 << 8 | Int($1) }
        // A made-up number must not keep the phone busy for hours.
        guard (1...10_000_000).contains(rounds) else { throw Problem.foreign }
        let key = try key(passphrase, file[mark.count..<(mark.count + 16)], rounds)
        guard let box = try? AES.GCM.SealedBox(combined: file[start...]), let text = try? AES.GCM.open(box, using: key, authenticating: file[..<start]) else { throw Problem.locked }
        struct Version: Decodable { let version: Int }
        guard let version = try? PropertyListDecoder().decode(Version.self, from: text).version else { throw Problem.foreign }
        guard version == 1 else { throw Problem.newer }
        do { return try PropertyListDecoder().decode(LensBackup.self, from: text) } catch { throw Problem.foreign }
    }

    private static func key(_ passphrase: String, _ salt: Data, _ rounds: Int) throws -> SymmetricKey {
        let words = Array(passphrase.precomposedStringWithCanonicalMapping.utf8CString.dropLast()), salt = [UInt8](salt)
        var key = [UInt8](repeating: 0, count: 32)
        guard CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), words, words.count, salt, salt.count, CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), UInt32(rounds), &key, key.count) == kCCSuccess
        else { throw Problem.locked }
        return SymmetricKey(data: key)
    }
}
