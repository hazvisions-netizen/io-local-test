import Foundation

/// The pieces of meetings on the phone's disk until the relay has them: a folder for each meeting,
/// by the relay's name for it, and a file for each piece, named by its number and when it began.
/// What is left of a meeting, because the relay was away or iOS ended Lens, is sent afterwards, and
/// then the meeting is ended there so that it is written up.
@MainActor
final class PieceShelf {
    struct Piece: Equatable {
        let url: URL
        let seq: Int
        let at: Date
    }

    /// The relay places nothing by a time older than thirty days.
    nonisolated static let oldest: TimeInterval = 28 * 86_400
    private static let ended = "ended"

    let folder: URL
    init(folder: URL) { self.folder = folder }

    /// The relay's names for meetings have only these letters; anything else is no place on the disk.
    private func place(_ meeting: String) -> URL? {
        guard !meeting.isEmpty, meeting.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) else { return nil }
        return folder.appendingPathComponent(meeting, isDirectory: true)
    }

    /// Writes a piece down, packed. The recording goes on whether or not Lens lives to send it.
    func add(_ sound: Data, meeting: String, seq: Int, at: Date) throws -> URL {
        guard let place = place(meeting) else { throw CocoaError(.fileWriteInvalidFileName) }
        try KeptFolder.make(folder)
        try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
        let url = place.appendingPathComponent(String(format: "%05d-%lld.wav", seq, Int64(at.timeIntervalSince1970 * 1000)))
        try PackedSound.packed(sound).write(to: url, options: KeptFolder.writing)
        return url
    }

    /// The meeting is over, though not all of it may have been sent, or the relay not told.
    func end(_ meeting: String, at: Date) {
        guard let place = place(meeting) else { return }
        try? KeptFolder.make(folder)
        try? FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
        try? Data(String(at.timeIntervalSince1970).utf8).write(to: place.appendingPathComponent(Self.ended), options: KeptFolder.writing)
    }

    /// The relay has all of it and knows that it is over.
    func forget(_ meeting: String) {
        if let place = place(meeting) { try? FileManager.default.removeItem(at: place) }
    }

    func pieces(_ meeting: String) -> [Piece] {
        guard let place = place(meeting), let files = try? FileManager.default.contentsOfDirectory(at: place, includingPropertiesForKeys: nil) else { return [] }
        return files.compactMap { url in
            let parts = url.deletingPathExtension().lastPathComponent.split(separator: "-")
            guard url.pathExtension == "wav", parts.count == 2, let seq = Int(parts[0]), let ms = Double(parts[1]) else { return nil }
            return Piece(url: url, seq: seq, at: Date(timeIntervalSince1970: ms / 1000))
        }.sorted { $0.seq < $1.seq }
    }

    /// The meetings of which something is left, but for the one being recorded.
    func meetings(but current: String? = nil) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0 != current && place($0) != nil }.sorted()
    }

    /// Sends what is left, a meeting at a time and its pieces in order. A piece goes from the disk
    /// when the relay has taken it or refused it for good; the folder when the relay was told that
    /// the meeting is over. Returns false when the relay did not answer: the rest waits.
    func sendLeft(
        but current: @MainActor () -> String?, now: Date = Date(),
        upload: @MainActor (_ sound: Data, _ meeting: String, _ seq: Int, _ at: Date) async throws -> Void,
        finish: @MainActor (_ meeting: String, _ at: Date) async throws -> Void
    ) async -> Bool {
        for meeting in meetings(but: current()) {
            guard let place = place(meeting) else { continue }
            var last = (try? Data(contentsOf: place.appendingPathComponent(Self.ended))).flatMap { Double(String(decoding: $0, as: UTF8.self)) }
                .map { Date(timeIntervalSince1970: $0) }
            let left = pieces(meeting)
            if last == nil, let final = left.last {
                // iOS ended Lens in the middle of it: it is over with the last thing there is. Written
                // down before anything is sent, for with the last piece the time of it would be gone.
                let sound = (try? Data(contentsOf: final.url)) ?? Data()
                let over = final.at.addingTimeInterval(PackedSound.seconds(sound))
                end(meeting, at: over)
                last = over
            }
            for piece in left {
                if let sound = try? Data(contentsOf: piece.url), now.timeIntervalSince(piece.at) < Self.oldest {
                    do {
                        try await upload(sound, meeting, piece.seq, piece.at)
                    } catch {
                        guard RelayCall.hopeless(error) else { return false }
                    }
                }
                try? FileManager.default.removeItem(at: piece.url)
            }
            guard let last else {
                forget(meeting)
                continue
            }
            do {
                try await finish(meeting, last)
            } catch {
                guard RelayCall.hopeless(error) else { return false }
            }
            forget(meeting)
        }
        return true
    }
}
