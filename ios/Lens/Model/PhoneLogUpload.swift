import Foundation

extension Relay {
    /// Send the journal's new lines. Returns the number of the next line the desktop wants, or nil when it was not reached.
    func sendJournal(_ batch: JournalBatch) async -> Int? {
        struct Reply: Decodable, Sendable { let next: Int? }
        let query = [URLQueryItem(name: "journal", value: batch.journal), URLQueryItem(name: "from", value: String(batch.from))]
        guard var request = try? request("/api/phone-log", query: query, method: "POST") else { return nil }
        request.setValue("text/plain", forHTTPHeaderField: "Content-Type")
        guard let reply: Reply = try? await send(request, body: Data(batch.text.utf8), timeout: 10) else { return nil }
        if let next = reply.next { return next }
        // A relay from before lines had numbers: it has put these few in place of all it had, so it is sent the whole.
        guard (try? await savePhoneLog(Data(batch.whole.utf8))) != nil else { return nil }
        return batch.from + batch.lines.count
    }
}
