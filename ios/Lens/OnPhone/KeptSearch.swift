import Foundation
import SQLite3

/// Looking through the text kept on this phone, by words and by time, and taking parts of it away.
///
/// The words are looked up in SQLite's own index (FTS5, which iOS and macOS have). It holds no second copy of the text. Where it is
/// missing, and for writing without spaces, the lines are read through instead, which is slower and finds the same words.
///
/// Apple's embeddings, for lines that mean the same in other words, were measured on 29 Dec 2026 on a Mac and left out: see
/// `ios/OnPhoneHarness/OnPhoneMemory.swift`.
extension KeptText {
    /// Lines that stand together, with those that were looked for among them.
    struct Passage: Sendable, Equatable, Identifiable {
        var lines: [Line]
        var hits: Set<Int64>
        /// How well it fits; the higher the better. Only to be compared within one look.
        var score: Double
        var id: Int64 { lines.first?.id ?? 0 }
        var span: ClosedRange<Date> { (lines.first?.at ?? .distantPast)...(lines.last?.at ?? .distantPast) }
        /// The line to show of it.
        var best: Line? { lines.first { hits.contains($0.id) } ?? lines.first }
    }

    /// What is looked for: lines with any of the words or phrases, best first, in any of the spans of time or in all of it.
    struct Look: Sendable, Equatable {
        var words: [String] = []
        /// Words one after another: "i ll" for "I'll".
        var phrases: [String] = []
        var spans: [Range<Date>] = []
        /// The last word may still be being typed.
        var typing = false
        /// What was taken for television, radio or a recording as well.
        var media = false
    }

    /// Lines before and after one that was found that are taken along, when they were said within that many seconds of it.
    private static let around = (before: 3, after: 3, seconds: 120.0)
    /// Quiet for so long, and what follows is another conversation. As in `PhoneMind`.
    static let quiet = 600.0

    // MARK: The index

    /// Called once, as the file is opened. The triggers keep the index right in the same step as the lines, so neither is ever without the other.
    func makeIndex() -> Bool {
        do {
            let fresh = try number("SELECT COUNT(*) FROM sqlite_master WHERE name = 'said'") == 0
            guard fresh else { return true }
            try run("BEGIN IMMEDIATE")
            do {
                // `porter`: "promised" is found by "promise", in English. The marks of Hindi and Marathi are part of their words.
                try run("CREATE VIRTUAL TABLE said USING fts5(text, content = 'lines', content_rowid = 'id', tokenize = \"porter unicode61 remove_diacritics 2 categories 'L* N* Co Mn Mc'\")")
                // Without this a deleted word stays in the index, marked as gone, until much later.
                try run("INSERT INTO said (said, rank) VALUES ('secure-delete', 1)")
                try makeTriggers()
                try run("INSERT INTO said (said) VALUES ('rebuild')")
                try run("COMMIT")
            } catch {
                try? run("ROLLBACK")
                throw error
            }
            return true
        } catch {
            OnPhoneLog.note("memory: no index of words here")
            return false
        }
    }

    private func makeTriggers() throws {
        try run("CREATE TRIGGER lines_in AFTER INSERT ON lines BEGIN INSERT INTO said (rowid, text) VALUES (new.id, new.text); END")
        try run("CREATE TRIGGER lines_out AFTER DELETE ON lines BEGIN INSERT INTO said (said, rowid, text) VALUES ('delete', old.id, old.text); END")
    }

    // MARK: Looking

    /// The passages that fit, best first. `most` lines are looked at; more than that fitted when `full` comes back true.
    func passages(_ look: Look, most: Int = 80) throws -> (found: [Passage], full: Bool) {
        try lock.withLock {
            let hits = try hits(look, most)
            return (try joined(hits, look.media), hits.count == most)
        }
    }

    /// All that was said in those times, cut into conversations; with `media`, what was taken for television, radio or a recording too.
    func conversations(_ spans: [Range<Date>], media: Bool = false) throws -> [Passage] {
        try spans.flatMap { Self.conversations(try lines(from: $0.lowerBound, to: $0.upperBound, media: media)) }
    }

    static func conversations(_ lines: [Line]) -> [Passage] {
        var all: [Passage] = []
        for line in lines {
            if let last = all.last?.lines.last, line.at.timeIntervalSince(last.at) <= quiet {
                all[all.count - 1].lines.append(line)
            } else {
                all.append(Passage(lines: [line], hits: [], score: 0))
            }
        }
        return all
    }

    /// How many lines there are between each two of these moments.
    func counts(_ edges: [Date]) throws -> [Int] {
        try lock.withLock {
            try zip(edges, edges.dropFirst()).map { Int(try number("SELECT COUNT(*) FROM lines WHERE at >= ? AND at < ?", $0.timeIntervalSince1970, $1.timeIntervalSince1970)) }
        }
    }

    private typealias Hit = (line: Line, score: Double)

    private func hits(_ look: Look, _ most: Int) throws -> [Hit] {
        guard !(look.words + look.phrases).isEmpty else { return [] }
        let columns = Self.columns
        let times = (look.spans.isEmpty ? "" : " AND (" + look.spans.map { _ in "(lines.at >= ? AND lines.at < ?)" }.joined(separator: " OR ") + ")") + (look.media ? "" : Self.real)
        let edges: [any Sendable] = look.spans.flatMap { [$0.lowerBound.timeIntervalSince1970, $0.upperBound.timeIntervalSince1970] }
        var found: [Hit] = []
        let take = { (row: OpaquePointer) in found.append((Self.line(row), sqlite3_column_double(row, 7))) }
        if indexed, !look.words.contains(where: Self.unspaced) {
            // Each stands in quotes, so nothing in it is taken for an order to the index.
            var terms = look.phrases + look.words
            terms = terms.map { "\"\($0.replacingOccurrences(of: "\"", with: " "))\"" }
            if look.typing, let last = look.words.last, last.count > 1 { terms[terms.count - 1] += "*" }
            // CROSS: the words first and then their times. The other way round each line of the time would be a look of its own.
            try each("SELECT \(columns), -said.rank FROM said CROSS JOIN lines ON lines.id = said.rowid WHERE said MATCH ?\(times) ORDER BY said.rank, lines.at DESC LIMIT ?",
                     [terms.joined(separator: " OR ")] + edges + [Int64(most)], take)
        } else {
            let terms: [any Sendable] = (look.words + look.phrases.map { $0.replacingOccurrences(of: " ", with: "_") })
                .map { "%" + $0.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "%", with: "\\%") + "%" }
            let score = terms.map { _ in "(lines.text LIKE ? ESCAPE '\\')" }.joined(separator: " + ")
            try each("SELECT * FROM (SELECT \(columns), \(score) AS score FROM lines WHERE 1\(times)) WHERE score > 0 ORDER BY score DESC, at DESC LIMIT ?", terms + edges + [Int64(most)], take)
        }
        return found
    }

    /// Chinese, Japanese, Thai and the like, where the index would take a whole sentence for one word.
    static func unspaced(_ word: String) -> Bool {
        word.unicodeScalars.contains { (0x0E00...0x0EFF).contains($0.value) || (0x1000...0x109F).contains($0.value) || (0x1780...0x17FF).contains($0.value) || (0x3040...0x9FFF).contains($0.value) || $0.value >= 0x20000 }
    }

    /// The lines found with those around them, each line only once.
    private func joined(_ hits: [Hit], _ media: Bool) throws -> [Passage] {
        let real = media ? "" : Self.real
        var all: [Passage] = []
        for hit in hits.sorted(by: { ($0.line.at, $0.line.id) < ($1.line.at, $1.line.id) }) {
            let at = hit.line.at.timeIntervalSince1970, id = hit.line.id
            var near: [Line] = []
            try each("SELECT \(Self.columns) FROM lines WHERE (at, id) < (?, ?) AND at >= ?\(real) ORDER BY at DESC, id DESC LIMIT ?", [at, id, at - Self.around.seconds, Int64(Self.around.before)]) { near.insert(Self.line($0), at: 0) }
            near.append(hit.line)
            try each("SELECT \(Self.columns) FROM lines WHERE (at, id) > (?, ?) AND at <= ?\(real) ORDER BY at, id LIMIT ?", [at, id, at + Self.around.seconds, Int64(Self.around.after)]) { near.append(Self.line($0)) }
            if let last = all.last, last.lines.contains(where: { $0.id == near[0].id }) {
                let had = Set(last.lines.map(\.id))
                all[all.count - 1].lines += near.filter { !had.contains($0.id) }
                all[all.count - 1].hits.insert(id)
                // Two words asked for in lines close together are worth more than either alone.
                all[all.count - 1].score = max(last.score, hit.score) + min(last.score, hit.score) / 2
            } else {
                all.append(Passage(lines: near, hits: [id], score: hit.score))
            }
        }
        return all.sorted { ($0.score, $0.span.upperBound) > ($1.score, $1.span.upperBound) }
    }

    // MARK: Taking away

    /// Many lines at once.
    func add(_ lines: [Line]) throws { try whole { for line in lines { try insert(line) } } }

    /// Deletes these lines, and overwrites them. What is noted as done stays so, and does not come back.
    func delete(_ ids: some Sequence<Int64> & Sendable) throws { try whole { for id in ids { try run("DELETE FROM lines WHERE id = ?", id) } } }

    func delete(from: Date, to: Date) throws { try whole { try run("DELETE FROM lines WHERE at >= ? AND at < ?", from.timeIntervalSince1970, to.timeIntervalSince1970) } }

    /// All of them. Without the triggers, which would take the words out of the index line by line.
    func clearLines() throws {
        guard indexed else { return try run("DELETE FROM lines") }
        try run("BEGIN IMMEDIATE")
        do {
            for name in ["lines_in", "lines_out"] { try run("DROP TRIGGER \(name)") }
            try run("DELETE FROM lines")
            try run("INSERT INTO said (said) VALUES ('delete-all')")
            try makeTriggers()
            try run("COMMIT")
        } catch {
            try? run("ROLLBACK")
            throw error
        }
    }

    private func whole(_ work: () throws -> Void) throws {
        try lock.withLock {
            try run("BEGIN IMMEDIATE")
            do {
                try work()
                try run("COMMIT")
            } catch {
                try? run("ROLLBACK")
                throw error
            }
        }
    }
}
