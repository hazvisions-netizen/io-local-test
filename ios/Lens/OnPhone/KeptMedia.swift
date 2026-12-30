import Foundation
import SQLite3

/// The marks for television, radio and recordings beside the text kept on this phone. A marked line stays, and
/// `lines(from:to:)` leaves it out unless it is asked for.
extension KeptText {
    /// As it is stored. The last two were set by the wearer, and the rule never changes them.
    enum Mark: Int64, Sendable {
        case none, media, saidMedia, saidReal
        var isMedia: Bool { self == .media || self == .saidMedia }
    }

    func makeMedia() throws {
        // -1, and 1 for the loudness, where it is not known.
        try run("CREATE TABLE IF NOT EXISTS media (line INTEGER PRIMARY KEY, mark INTEGER NOT NULL, seconds REAL NOT NULL, who TEXT NOT NULL, loudness REAL NOT NULL, under REAL NOT NULL, song REAL NOT NULL)")
        try run("CREATE TRIGGER IF NOT EXISTS media_gone AFTER DELETE ON lines BEGIN DELETE FROM media WHERE line = OLD.id; END")
    }

    /// Called with the lock held, for the line just written.
    func note(_ heard: MediaLine, of line: Int64) throws {
        try run("INSERT OR REPLACE INTO media VALUES (?, ?, ?, ?, ?, ?, ?)", line, (heard.marked ? Mark.media : .none).rawValue, heard.seconds, heard.who.rawValue, heard.loudness ?? 1, heard.under ?? -1, heard.song ?? -1)
    }

    private struct Row {
        let id: Int64
        var mark: Mark
        var line: MediaLine
    }

    /// The hour that ends at that time, with the lines nothing is known of but their words.
    private func hour(_ end: Date) throws -> [Row] {
        var found: [Row] = []
        try each("SELECT id, at, text, COALESCE(mark, 0), COALESCE(seconds, 0), COALESCE(who, ''), COALESCE(loudness, 1), COALESCE(under, -1), COALESCE(song, -1) FROM lines LEFT JOIN media ON line = id WHERE at >= ? AND at <= ? ORDER BY at, id",
                 [end.timeIntervalSince1970 - MediaEar.hour, end.timeIntervalSince1970]) { row in
            func text(_ at: Int32) -> String { sqlite3_column_text(row, at).map { String(cString: $0) } ?? "" }
            func known(_ at: Int32, _ holds: (Double) -> Bool) -> Double? { [sqlite3_column_double(row, at)].first(where: holds) }
            let words = text(2), mark = Mark(rawValue: sqlite3_column_int64(row, 3)) ?? .none
            var line = MediaLine(at: Date(timeIntervalSince1970: sqlite3_column_double(row, 1)), seconds: known(4) { $0 > 0 } ?? Double(words.count) / 15,
                                 who: .init(rawValue: text(5)) ?? .unknown, loudness: known(6) { $0 <= 0 }, under: known(7) { $0 >= 0 }, song: known(8) { $0 >= 0 },
                                 marked: mark.isMedia, said: mark == .saidMedia ? .media : mark == .saidReal ? .real : nil)
            line.read(words)
            found.append(Row(id: sqlite3_column_int64(row, 0), mark: mark, line: line))
        }
        return found
    }

    /// Called with the lock held.
    func set(_ mark: Mark, _ line: Int64) throws {
        try run("INSERT INTO media VALUES (?, ?, 0, '', 1, -1, -1) ON CONFLICT (line) DO UPDATE SET mark = excluded.mark", line, mark.rawValue)
    }

    private func together(_ work: () throws -> Void) throws {
        try run("BEGIN IMMEDIATE")
        do {
            try work()
            try run("COMMIT")
        } catch {
            try? run("ROLLBACK")
            throw error
        }
    }

    /// Judges the line at that time, the newest there is then, and marks what the rule says.
    @discardableResult
    func judgeMedia(at: Date, by ear: MediaEar) throws -> MediaVerdict {
        let learnt = ear.taught
        return try lock.withLock {
            let rows = try hour(at)
            let made = MediaVerdict.judge(rows.map(\.line), learnt)
            if !made.mark.isEmpty || !made.clear.isEmpty {
                try together {
                    for place in made.mark { try set(.media, rows[place].id) }
                    for place in made.clear { try set(.none, rows[place].id) }
                }
            }
            return made
        }
    }

    /// The wearer says of these lines that they were real, or were not. It is never overruled, and `ear` learns from it.
    func setMedia(_ media: Bool, _ ids: Set<Int64>, _ ear: MediaEar) throws {
        let (rows, chosen): ([Row], [Int]) = try lock.withLock {
            var last: Double?
            for id in ids {
                let at = try number("SELECT COALESCE(MAX(at), -1) FROM lines WHERE id = ?", id)
                if at >= 0 { last = max(last ?? at, at) }
            }
            guard let last else { return ([], []) }
            let rows = try hour(Date(timeIntervalSince1970: last))
            // The wearer's own words are theirs, unless they are all that was chosen.
            let all = rows.indices.filter { ids.contains(rows[$0].id) }
            let others = media ? all.filter { rows[$0].line.who != .wearer } : all
            let chosen = others.isEmpty ? all : others
            let kept = Set(all).subtracting(chosen).map { rows[$0].id }
            try together { for id in ids where !kept.contains(id) { try set(media ? .saidMedia : .saidReal, id) } }
            return (rows, chosen)
        }
        if !chosen.isEmpty { ear.correct(rows.map(\.line), chosen, media ? .media : .real) }
    }
}

/// Which lines one tap is about.
enum MediaRun {
    /// This long with nothing said ends a stretch.
    static let pause = 180.0

    /// `lines` in the order they were said. From a marked one, the whole marked run around it. From another, that one and what follows
    /// it until a pause or a marked one: a film begins where it begins, and what was said before it was real.
    static func around(_ at: Int, _ lines: [(at: Date, media: Bool)]) -> ClosedRange<Int> {
        func joined(_ one: Int, _ next: Int) -> Bool {
            lines[one].media == lines[next].media && lines[next].at.timeIntervalSince(lines[one].at) <= pause
        }
        var (first, last) = (at, at)
        if lines[at].media { while first > 0, joined(first - 1, first) { first -= 1 } }
        while last + 1 < lines.count, joined(last, last + 1) { last += 1 }
        return first...last
    }
}
