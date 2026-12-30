import Foundation

/// The desk of `GlassesBackup` for a phone with no relay: it asks for the parts of the glasses' storage that exist nowhere else, and
/// keeps them in memory. The relay's (relay/backup.mjs) copies and checks both chips; this takes only its regions marked `unit`,
/// about half a megabyte: the Bluetooth address, the radio's calibration and the licence, the pairings, and the settings. The rest of
/// the glasses is RayNeo's own system and io-local, which can be had again. Nothing is written to the glasses.
actor PhoneBackupDesk: BackupDesk {
    struct Region: Sendable, Equatable {
        var name: String
        var start: Int
        var end: Int
    }

    /// As NOR_REGIONS in relay/backup.mjs, in its order.
    static let regions = [
        Region(name: "factory", start: 0xFF8000, end: 0x1000000), Region(name: "misc", start: 0xFE0000, end: 0xFF8000), Region(name: "data", start: 0xD80000, end: 0xDE0000),
        Region(name: "ota_info", start: 0x180000, end: 0x188000), Region(name: "ota_flag", start: 0x188000, end: 0x190000),
    ]
    private static let unit = 512
    /// After so many rounds that bring nothing new it cannot be read.
    private static let tries = 8

    private let regions: [Region]
    private var missing: [Int]
    private let whole: Int
    private var parts: [Int: Data] = [:]
    private var dry = 0
    /// The glasses have said, on this connection, that they are these.
    private var greeted = false
    /// Whose storage this is. Other glasses are not read into the same copy.
    private(set) var address: String?
    private(set) var firmware = ""

    /// Fewer regions are for the tests.
    init(regions: [Region] = PhoneBackupDesk.regions) {
        self.regions = regions
        missing = regions.flatMap { stride(from: $0.start, to: $0.end, by: Self.unit) }
        whole = missing.count
    }

    /// Each region by name, once all of it is there.
    var made: [String: Data]? {
        guard missing.isEmpty else { return nil }
        return Dictionary(uniqueKeysWithValues: regions.map { region in
            (region.name, stride(from: region.start, to: region.end, by: Self.unit).reduce(into: Data()) { $0.append(parts[$1] ?? Data()) })
        })
    }

    private struct Told: Decodable { let ok: Int?; let s: Int?; let mac: String?; let fw: String?; let d: Int?; let o: Int?; let n: Int?; let c: UInt32? }

    func next(id: String?, answers: Data) async throws -> GlassesBackup.Step {
        let before = missing.count
        if id == nil { greeted = false }
        var problem: String?
        for (kind, json, data) in Self.split(answers) {
            guard let told = try? JSONDecoder().decode(Told.self, from: json), told.ok == 1 else { continue }
            if kind == 20, told.s == 0, let mac = told.mac {
                if let address, address != mac { problem = "These are other glasses than the ones this was begun with." }
                if address == nil { (address, firmware) = (mac, told.fw ?? "") }
                greeted = address == mac
            } else if kind == 21, told.d == 0, let at = told.o, data.count == Self.unit, Self.crc32(data) == told.c, missing.contains(at) {
                parts[at] = data
            }
        }
        missing.removeAll { parts[$0] != nil }
        dry = greeted && missing.count == before ? dry + 1 : 0
        if dry > Self.tries { problem = "Part of the glasses' storage could not be read." }
        let asks = greeted ? missing.prefix(48).map { GlassesBackup.Ask(k: 21, j: "{\"d\":0,\"o\":\($0),\"n\":\(Self.unit)}") } : [.init(k: 20, j: "{\"s\":0}")]
        return GlassesBackup.Step(id: address, requests: missing.isEmpty ? [] : asks, phase: "unit", line: problem ?? "Copying what only these glasses have",
                                  progress: Double(whole - missing.count) / Double(whole), eta: nil, done: problem == nil && missing.isEmpty, complete: missing.isEmpty, folder: nil, failed: problem != nil)
    }

    /// `GlassesBackup.Answer.packed`, taken apart.
    private static func split(_ all: Data) -> [(Int, Data, Data)] {
        let bytes = [UInt8](all)
        var at = 0, found: [(Int, Data, Data)] = []
        while at + 5 <= bytes.count {
            let json = Int(bytes[at + 1]) | Int(bytes[at + 2]) << 8, data = Int(bytes[at + 3]) | Int(bytes[at + 4]) << 8
            guard at + 5 + json + data <= bytes.count else { break }
            found.append((Int(bytes[at]), Data(bytes[(at + 5)..<(at + 5 + json)]), Data(bytes[(at + 5 + json)..<(at + 5 + json + data)])))
            at += 5 + json + data
        }
        return found
    }

    static func crc32(_ data: Data) -> UInt32 {
        var sum: UInt32 = 0xFFFF_FFFF
        for byte in data {
            sum ^= UInt32(byte)
            for _ in 0..<8 { sum = sum & 1 == 1 ? sum >> 1 ^ 0xEDB8_8320 : sum >> 1 }
        }
        return ~sum
    }
}
