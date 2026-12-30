import Foundation
import SQLite3

/// What was heard, as text, kept on this phone: the words of sound the glasses held while the phone was away, and of live
/// sound where the wearer switched that on. It is in no backup, and is kept until the wearer deletes it.
///
/// The words of a stretch of kept sound and the note that this stretch is done are written as one. So a stretch is never
/// turned into text twice, and never counted as done without its words, wherever Lens is broken off.
final class KeptText: @unchecked Sendable {
    struct Line: Sendable, Equatable, Identifiable {
        var id: Int64 = 0
        var at: Date
        var text: String
        /// Whether the time is known. Otherwise it is the best guess there is.
        var sure = true
        /// It came late, from what the glasses had kept.
        var late = false
        /// Whether it was taken for television, radio or a recording, and by whom (`KeptMedia`).
        var mark = Mark.none
        /// What is known of its sound, for a line about to be written.
        var heard: MediaLine?
        /// Whether the wearer said it, by the glasses' own mark. nil when that is not known, as mostly.
        var own: Bool?
    }

    let lock = NSLock()
    let db: OpaquePointer
    /// Its words can be looked up quickly (KeptSearch.swift).
    private(set) var indexed = false

    init(folder: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var folder = folder
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
        var made: OpaquePointer?
        let file = folder.appendingPathComponent("heard.sqlite").path
        guard sqlite3_open_v2(file, &made, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK, let made else {
            sqlite3_close(made)
            throw Self.broken
        }
        db = made
        do {
            sqlite3_busy_timeout(db, 2000)
            // What is deleted is overwritten too.
            try run("PRAGMA secure_delete = ON")
            // On disk for certain before the glasses are told to forget the sound.
            try run("PRAGMA synchronous = FULL")
            #if os(iOS)
            try run("PRAGMA fullfsync = ON")
            #endif
            try run("CREATE TABLE IF NOT EXISTS lines (id INTEGER PRIMARY KEY, at REAL NOT NULL, text TEXT NOT NULL, sure INTEGER NOT NULL, late INTEGER NOT NULL)")
            try run("CREATE INDEX IF NOT EXISTS lines_at ON lines (at)")
            // Which blocks of which start of the glasses are done, when, how long they were, and whether on the battery.
            try run("CREATE TABLE IF NOT EXISTS done (start TEXT NOT NULL, first INTEGER NOT NULL, last INTEGER NOT NULL, seconds REAL NOT NULL, finished REAL NOT NULL, battery INTEGER NOT NULL)")
            try run("CREATE INDEX IF NOT EXISTS done_start ON done (start, first)")
            try run("CREATE TABLE IF NOT EXISTS marks (name TEXT PRIMARY KEY, value INTEGER NOT NULL)")
            try makeMedia()
            if try number("SELECT COUNT(*) FROM pragma_table_info('lines') WHERE name = 'own'") == 0 { try run("ALTER TABLE lines ADD COLUMN own INTEGER") }
            indexed = makeIndex()
        } catch {
            sqlite3_close(db)
            throw error
        }
    }

    deinit { sqlite3_close(db) }

    static let broken = KeptProblem("Lens could not write to its own storage on this phone.")

    // MARK: Kept sound

    /// The words of a stretch and that it is done, both or neither.
    func save(_ stretch: KeptStretch, _ lines: [Line], finished: Date, battery: Bool) throws {
        try lock.withLock {
            try run("BEGIN IMMEDIATE")
            do {
                for line in lines { try insert(line) }
                try run("INSERT INTO done VALUES (?, ?, ?, ?, ?, ?)", stretch.start, Int64(stretch.blocks.lowerBound), Int64(stretch.blocks.upperBound),
                        stretch.seconds, finished.timeIntervalSince1970, Int64(battery ? 1 : 0))
                try run("COMMIT")
            } catch {
                try? run("ROLLBACK")
                throw error
            }
        }
    }

    /// Blocks that were heard as they came: they are not to be turned into text again if the glasses kept them as well.
    func heardLive(_ start: String, _ runs: [ClosedRange<UInt32>]) throws {
        try lock.withLock {
            for run in runs {
                guard try !covered(start, run) else { continue }
                try self.run("INSERT INTO done VALUES (?, ?, ?, 0, 0, 0)", start, Int64(run.lowerBound), Int64(run.upperBound))
            }
        }
    }

    func isDone(_ start: String, _ block: UInt32) throws -> Bool {
        try lock.withLock { try covered(start, block...block) }
    }

    /// Whether any of it is done, so that it has to be cut afresh.
    func touches(_ stretch: KeptStretch) throws -> Bool {
        try lock.withLock {
            try number("SELECT COUNT(*) FROM done WHERE start = ? AND first <= ? AND last >= ?", stretch.start, Int64(stretch.blocks.upperBound), Int64(stretch.blocks.lowerBound)) > 0
        }
    }

    /// Seconds of kept sound done since then, all of it or only what was done on the battery.
    func done(since: Date, onBattery: Bool = false) throws -> Double {
        try lock.withLock {
            try number("SELECT COALESCE(SUM(seconds), 0) FROM done WHERE finished >= ?" + (onBattery ? " AND battery = 1" : ""), since.timeIntervalSince1970)
        }
    }

    /// The backlog was a long one, and is until none of it is left.
    var long: Bool {
        get { lock.withLock { (try? number("SELECT COALESCE(MAX(value), 0) FROM marks WHERE name = 'long'")) == 1 } }
        set { lock.withLock { try? run("INSERT OR REPLACE INTO marks VALUES ('long', ?)", Int64(newValue ? 1 : 0)) } }
    }

    // MARK: Lines

    func add(_ line: Line) throws { try lock.withLock { try insert(line) } }

    /// Whatever was said in that time, in the order it was said: without what was taken for television, radio or a recording,
    /// unless `media` asks for that too.
    func lines(from: Date, to: Date, media: Bool = false) throws -> [Line] {
        try lock.withLock {
            var found: [Line] = []
            try each("SELECT \(Self.columns) FROM lines WHERE at >= ? AND at < ?\(media ? "" : Self.real) ORDER BY at, id", [from.timeIntervalSince1970, to.timeIntervalSince1970]) { found.append(Self.line($0)) }
            return found
        }
    }

    /// For `line`, from the table `lines` however else it is joined.
    static let columns = "lines.id, lines.at, lines.text, lines.sure, lines.late, lines.own, \(marked)"
    private static let marked = "COALESCE((SELECT mark FROM media WHERE line = lines.id), 0)"
    /// Added to a condition: only what was not taken for television, radio or a recording.
    static let real = " AND \(marked) NOT IN (1, 2)"
    static func line(_ row: OpaquePointer) -> Line {
        Line(id: sqlite3_column_int64(row, 0), at: Date(timeIntervalSince1970: sqlite3_column_double(row, 1)),
             text: sqlite3_column_text(row, 2).map { String(cString: $0) } ?? "", sure: sqlite3_column_int64(row, 3) == 1, late: sqlite3_column_int64(row, 4) == 1,
             mark: Mark(rawValue: sqlite3_column_int64(row, 6)) ?? .none, own: sqlite3_column_type(row, 5) == SQLITE_NULL ? nil : sqlite3_column_int64(row, 5) == 1)
    }

    /// The time of the first and the last line, when there are any.
    func span() throws -> ClosedRange<Date>? {
        try lock.withLock {
            guard try number("SELECT COUNT(*) FROM lines") > 0 else { return nil }
            let first = try number("SELECT MIN(at) FROM lines"), last = try number("SELECT MAX(at) FROM lines")
            return Date(timeIntervalSince1970: first)...Date(timeIntervalSince1970: last)
        }
    }

    /// Deletes the text. What is done stays noted, so that it does not come back.
    func deleteAll() throws { try lock.withLock { try clearLines() } }

    // MARK: SQLite

    func insert(_ line: Line) throws {
        // -1 for a voice that is not known, which is kept as no value.
        try run("INSERT INTO lines (at, text, sure, late, own) VALUES (?, ?, ?, ?, NULLIF(?, -1))", line.at.timeIntervalSince1970, line.text, Int64(line.sure ? 1 : 0), Int64(line.late ? 1 : 0),
                Int64(line.own.map { $0 ? 1 : 0 } ?? -1))
        if let heard = line.heard {
            try note(heard, of: sqlite3_last_insert_rowid(db))
        } else if line.mark != .none {
            // Out of a backup: only what it was taken for is known.
            try set(line.mark, sqlite3_last_insert_rowid(db))
        }
    }

    private func covered(_ start: String, _ blocks: ClosedRange<UInt32>) throws -> Bool {
        try number("SELECT COUNT(*) FROM done WHERE start = ? AND first <= ? AND last >= ?", start, Int64(blocks.lowerBound), Int64(blocks.upperBound)) > 0
    }

    func number(_ sql: String, _ values: any Sendable...) throws -> Double {
        var found = 0.0
        try each(sql, values) { found = sqlite3_column_double($0, 0) }
        return found
    }

    func run(_ sql: String, _ values: any Sendable...) throws { try each(sql, values) { _ in } }

    func each(_ sql: String, _ values: [any Sendable], _ row: (OpaquePointer) -> Void) throws {
        var made: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &made, nil) == SQLITE_OK, let made else { throw Self.broken }
        defer { sqlite3_finalize(made) }
        for (at, value) in values.enumerated() {
            let place = Int32(at + 1)
            let bound = switch value {
            case let value as Int64: sqlite3_bind_int64(made, place, value)
            case let value as Double: sqlite3_bind_double(made, place, value)
            // The text is copied: it need not outlive this call.
            case let value as String: sqlite3_bind_text(made, place, value, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            default: SQLITE_MISUSE
            }
            guard bound == SQLITE_OK else { throw Self.broken }
        }
        while true {
            switch sqlite3_step(made) {
            case SQLITE_ROW: row(made)
            case SQLITE_DONE: return
            default: throw Self.broken
            }
        }
    }
}

struct KeptProblem: LocalizedError, Sendable, Equatable {
    let words: String
    init(_ words: String) { self.words = words }
    var errorDescription: String? { words }
}
