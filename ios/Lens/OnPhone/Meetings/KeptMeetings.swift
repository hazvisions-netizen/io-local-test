import Foundation

/// A meeting recorded with no relay, as it is kept on this phone.
struct KeptMeeting: Codable, Sendable, Equatable, Identifiable {
    struct Line: Codable, Sendable, Equatable {
        var at: Date
        var text: String
        /// Marked by the glasses as the wearer's own voice.
        var mine = false
        /// It came late, from what the glasses kept while the phone was away.
        var late: Bool?
    }

    /// Who wrote it up.
    enum Writer: String, Codable, Sendable { case account, phone }

    var id: String
    var title = "Meeting"
    var started: Date
    /// nil while it is being recorded.
    var ended: Date?
    /// In the order they were said.
    var lines: [Line] = []
    /// Sound whose text is saved, by its number.
    var heard: Set<Int> = []
    /// Seconds of sound that no text could be made of.
    var missed: Double?
    var writeUp: WriteUp?
    /// The same as text with headings, to be shared.
    var summary = ""
    var by: Writer?
    var written: Date?
    /// Lines came after it was written up, the last of them then.
    var stale: Date?
    /// Why it is not written up yet, for the wearer.
    var problem: String?
    /// How often it was asked for in vain, not counting when nobody could be reached.
    var tries: Int?
    /// The parts of a long one that are done, and what they were made from, so that a write-up broken off goes on.
    var parts: [WriteUp]?
    var partsOf: String?
    /// The wearer's own tasks went to Reminders once: they are not added again when it is written afresh.
    var reminded: Bool?

    var needsWriting: Bool { ended != nil && (written == nil || stale != nil) }

    /// For the card before the next one with the same people: what was decided and taken on, or else the main point.
    var past: AheadRules.Past? {
        guard let writeUp, !writeUp.isEmpty else { return nil }
        let kept = writeUp.decisions.map(\.text) + writeUp.tasks.map { "\($0.owner): \($0.task)" + ($0.due.isEmpty ? "" : " (\($0.due))") }
        return .init(day: DayNotes.key(started), title: title, lines: kept.isEmpty ? writeUp.point.map(\.text) : kept)
    }

    /// The write-up as text, to be shared, with the marked moments as the relay puts them there.
    func shared(_ marks: [MarkedMoment]) -> String { marks.isEmpty ? summary : summary + "\n\n## Marked\n" + marks.map { "- " + $0.line }.joined(separator: "\n") }
}

/// One stretch of a meeting's sound, waiting to be turned into text.
struct MeetingSound: Sendable, Equatable {
    var number: Int
    var began: Date
    var samples: [Int16]
    /// For each 20 ms whether the glasses marked it as the wearer's: 0 no, 1 yes, 2 not said.
    var own: [UInt8]
    var seconds: Double { Double(samples.count) / Double(SilenceGate.rate) }

    static let frame = 320

    /// How much of it from `start` to `end` is the wearer's, as the rule `ownVerdict` takes it.
    func share(_ start: Double, _ end: Double) -> JSONValue {
        let from = max(0, Int(start * 50)), to = min(own.count, Int((end * 50).rounded(.up)))
        guard from < to else { return .null }
        let said = own[from..<to].filter { $0 != 2 }
        return ["frames": .int(said.count), "own": .int(said.count { $0 == 1 })]
    }
}

/// The meetings kept on this phone: a file of text for each, and beside it the sound that is not text yet. In no backup. The text of
/// a stretch and that it is done are written as one, and only then does its sound go. So wherever Lens is closed, nothing is lost and
/// nothing is there twice.
final class KeptMeetings: @unchecked Sendable {
    static let broken = KeptProblem("Lens could not write the meeting to its own storage on this phone.")

    private let folder: URL
    private let lock = NSLock()
    private var all: [String: KeptMeeting] = [:]
    /// The stretch being recorded: not to be read yet. After a restart there is none, and what was written of it is read like the others.
    private var open: (id: String, number: Int)?

    init(folder: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var folder = folder
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
        self.folder = folder
        for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) where file.pathExtension == "json" {
            guard let made = try? JSONDecoder().decode(KeptMeeting.self, from: Data(contentsOf: file)) else {
                OnPhoneLog.note("meetings: one could not be read")
                continue
            }
            all[made.id] = made
        }
        // Sound whose text is saved, and sound of a meeting that is deleted.
        for (id, numbers) in sounds() {
            for number in numbers where all[id]?.heard.contains(number) != false { try? FileManager.default.removeItem(at: file(id, number)) }
        }
    }

    // MARK: Meetings

    /// The newest first.
    var list: [KeptMeeting] { lock.withLock { all.values.sorted { $0.started > $1.started } } }
    subscript(_ id: String) -> KeptMeeting? { lock.withLock { all[id] } }

    func begin(_ meeting: KeptMeeting) throws { try lock.withLock { try write(meeting) } }

    /// False when it was deleted meanwhile: then nothing is written.
    @discardableResult
    func change(_ id: String, _ act: (inout KeptMeeting) -> Void) throws -> Bool {
        try lock.withLock {
            guard var one = all[id] else { return false }
            act(&one)
            if one != all[id] { try write(one) }
            return true
        }
    }

    func delete(_ id: String) throws {
        try lock.withLock {
            // The sound first: broken off between the two, the meeting is still there to be deleted again.
            for number in sounds()[id] ?? [] { try FileManager.default.removeItem(at: file(id, number)) }
            if all[id] != nil { try FileManager.default.removeItem(at: file(id)) }
            all[id] = nil
        }
    }

    func deleteAll() throws { for one in list { try delete(one.id) } }

    private func write(_ meeting: KeptMeeting) throws {
        do {
            #if os(iOS)
            // To be reached with the phone locked, once it was unlocked after a restart.
            try JSONEncoder().encode(meeting).write(to: file(meeting.id), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            #else
            try JSONEncoder().encode(meeting).write(to: file(meeting.id), options: .atomic)
            #endif
        } catch { throw Self.broken }
        all[meeting.id] = meeting
    }

    private func file(_ id: String) -> URL { folder.appendingPathComponent("\(id).json") }

    // MARK: Sound

    // A stretch is a file: when it began, then for each 20 ms its mark and its samples. It grows while it is recorded.
    private static let block = 1 + MeetingSound.frame * 2

    private func file(_ id: String, _ number: Int) -> URL { folder.appendingPathComponent("\(id)_\(number).sound") }

    private func sounds() -> [String: [Int]] {
        var found: [String: [Int]] = [:]
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where name.hasSuffix(".sound") {
            let parts = name.dropLast(6).split(separator: "_")
            if parts.count == 2, let number = Int(parts[1]) { found[String(parts[0]), default: []].append(number) }
        }
        return found.mapValues { $0.sorted() }
    }

    /// The number of the next stretch of a meeting.
    func nextNumber(_ id: String) -> Int {
        lock.withLock { max(sounds()[id]?.last ?? -1, all[id]?.heard.max() ?? -1) + 1 }
    }

    /// Writes down more of the stretch that is being recorded. `own` is one mark for each 20 ms of `samples`.
    func record(_ id: String, _ number: Int, began: Date, _ samples: [Int16], own: [UInt8]) throws {
        var more = Data(capacity: own.count * Self.block)
        for (at, mark) in own.enumerated() {
            more.append(mark)
            samples[at * MeetingSound.frame..<(at + 1) * MeetingSound.frame].withUnsafeBytes { more.append(contentsOf: $0) }
        }
        try lock.withLock {
            guard all[id] != nil else { return }
            let file = file(id, number)
            do {
                if let had = try? FileHandle(forWritingTo: file) {
                    defer { try? had.close() }
                    try had.seekToEnd()
                    try had.write(contentsOf: more)
                } else {
                    var began = began.timeIntervalSince1970
                    #if os(iOS)
                    try (Data(bytes: &began, count: 8) + more).write(to: file, options: .completeFileProtectionUntilFirstUserAuthentication)
                    #else
                    try (Data(bytes: &began, count: 8) + more).write(to: file)
                    #endif
                }
            } catch { throw Self.broken }
            open = (id, number)
        }
    }

    /// The stretch being recorded is over and may be read.
    func close() { lock.withLock { open = nil } }

    /// The stretches of a meeting that wait to be turned into text, oldest first.
    func waiting(_ id: String) -> [Int] {
        lock.withLock { (sounds()[id] ?? []).filter { number in open.map { $0 != (id, number) } ?? true } }
    }

    func sound(_ id: String, _ number: Int) -> MeetingSound? {
        guard let data = try? Data(contentsOf: file(id, number)), data.count >= 8 else { return nil }
        let began = data.withUnsafeBytes { $0.loadUnaligned(as: Double.self) }
        let blocks = (data.count - 8) / Self.block
        var made = MeetingSound(number: number, began: Date(timeIntervalSince1970: began), samples: [Int16](repeating: 0, count: blocks * MeetingSound.frame), own: [])
        made.own.reserveCapacity(blocks)
        data.withUnsafeBytes { from in
            made.samples.withUnsafeMutableBytes { to in
                for at in 0..<blocks {
                    let place = 8 + at * Self.block
                    made.own.append(from[place])
                    to.baseAddress!.advanced(by: at * MeetingSound.frame * 2).copyMemory(from: from.baseAddress!.advanced(by: place + 1), byteCount: MeetingSound.frame * 2)
                }
            }
        }
        return made
    }

    /// The text of a stretch is saved, and then its sound is deleted.
    func heard(_ id: String, _ number: Int, _ lines: [KeptMeeting.Line], missed: Double = 0) throws {
        try change(id) { one in
            guard one.heard.insert(number).inserted else { return }
            one.lines = Self.sorted(one.lines + lines)
            if missed > 0 { one.missed = (one.missed ?? 0) + missed }
            if one.written != nil, !lines.isEmpty { one.stale = Date() }
        }
        try? FileManager.default.removeItem(at: file(id, number))
    }

    /// Lines from what the glasses kept that belong in this meeting. Those it has are not taken twice, and `media`, those since taken
    /// for television, radio or a recording, go again.
    func late(_ id: String, _ lines: [KeptMeeting.Line], media: [KeptMeeting.Line] = [], now: Date) throws {
        func name(_ line: KeptMeeting.Line) -> String { "\(line.at.timeIntervalSince1970) \(line.text)" }
        try change(id) { one in
            let gone = Set(media.map(name)), kept = one.lines.filter { $0.late != true || !gone.contains(name($0)) }
            let had = Set(kept.filter { $0.late == true }.map(name)), fresh = lines.filter { !had.contains(name($0)) }
            guard !fresh.isEmpty || kept.count != one.lines.count else { return }
            one.lines = Self.sorted(kept + fresh)
            if one.written != nil { one.stale = now }
        }
    }

    private static func sorted(_ lines: [KeptMeeting.Line]) -> [KeptMeeting.Line] {
        lines.enumerated().sorted { ($0.element.at, $0.offset) < ($1.element.at, $1.offset) }.map(\.element)
    }
}

/// Writes a meeting's sound down as it comes from the glasses, in stretches of 8 to 20 seconds that end where nobody speaks. Every two
/// seconds what came goes to the disk, so no more than that is lost when Lens is closed.
final class MeetingTape {
    /// Not ended before this much unless it has been quiet for long.
    static let least = 8 * SilenceGate.rate, most = 20 * SilenceGate.rate
    private static let flush = 2 * SilenceGate.rate / MeetingSound.frame

    let id: String
    private let store: KeptMeetings
    private var number: Int
    private var began: Date?
    private var samples: [Int16] = []
    private var own: [UInt8] = []
    /// Samples in this stretch, those on the disk included.
    private var length = 0
    private var gate = SilenceGate()
    private var last = Date.distantPast

    init(_ store: KeptMeetings, _ id: String) {
        (self.store, self.id, number) = (store, id, store.nextNumber(id))
        gate.after = 6 * SilenceGate.rate / 10
    }

    /// True when a stretch ended with it. `marks` are the glasses' for each 20 ms, as `GlassesAudio.mark` makes them.
    func sound(_ chunk: [Int16], own marks: [UInt8]?, now: Date) throws -> Bool {
        guard !chunk.isEmpty else { return false }
        last = now
        if began == nil { began = now - Double(chunk.count) / Double(SilenceGate.rate) }
        add(chunk, marks)
        var still = false
        if case .close = gate.take(chunk) { still = true }
        if length >= Self.most || (still && length >= Self.least) { return try end() }
        if own.count >= Self.flush { try write() }
        return false
    }

    /// Nobody spoke for that many samples.
    func quiet(_ count: Int) throws -> Bool {
        guard began != nil, count > 0 else { return false }
        _ = gate.quiet(count)
        if count >= SilenceGate.rate * 3 / 2 || (count >= gate.after && length >= Self.least) { return try end() }
        add([Int16](repeating: 0, count: count), nil)
        return length >= Self.most ? try end() : false
    }

    /// Nothing came for a while: the glasses send nothing while nobody speaks.
    func tick(_ now: Date) throws -> Bool { began != nil && now.timeIntervalSince(last) >= 3 ? try end() : false }

    /// Ends the stretch. False when there is none.
    @discardableResult
    func end() throws -> Bool {
        guard began != nil else { return false }
        let short = samples.count % MeetingSound.frame
        if short > 0 { add([Int16](repeating: 0, count: MeetingSound.frame - short), nil) }
        try write()
        store.close()
        (began, length, samples, own) = (nil, 0, [], [])
        number += 1
        return true
    }

    private func add(_ chunk: [Int16], _ marks: [UInt8]?) {
        let had = samples.count
        samples += chunk
        length += chunk.count
        while own.count < samples.count / MeetingSound.frame {
            // The mark of the frame this one's middle lies in.
            let middle = own.count * MeetingSound.frame + MeetingSound.frame / 2 - had
            let at = max(0, middle) / MeetingSound.frame
            own.append(marks.map { $0.indices.contains(at) ? $0[at] & 3 : 2 } ?? 2)
        }
    }

    private func write() throws {
        guard let began, !own.isEmpty else { return }
        let count = own.count * MeetingSound.frame
        try store.record(id, number, began: began, Array(samples[..<count]), own: own)
        samples.removeFirst(count)
        own = []
    }
}
