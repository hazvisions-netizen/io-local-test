import SwiftUI

/// Joins the marked moments to the rest of Lens: from the glasses and from "Hey Claude, mark that", to the relay or to
/// this phone's own list, and to the page they are shown on.
@MainActor
final class MomentsRunner {
    static let shared = MomentsRunner()

    let store: MarkedMoments
    private var handing = false

    private init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
        store = MarkedMoments(folder: base.appendingPathComponent("marked", isDirectory: true))
    }

    /// Marked on the glasses. Once this returns they may forget it.
    func tapped(id: String, at: Date) throws {
        try store.add(.init(id: id, at: at, waits: !BrainMode.isPhone))
        LinkJournal.note("a moment was marked on the glasses")
        Task { await handOver() }
    }

    /// Said, with Lens working on this phone alone. With a relay it is the relay that keeps it.
    func said(at: Date, note: String) throws {
        try store.add(.init(id: UUID().uuidString, at: at, from: "voice", note: note.isEmpty ? nil : note))
    }

    /// What waits goes to the relay, oldest first; what it cannot be reached for stays until the next time.
    func handOver() async {
        guard !handing, let relay = Relay.current else { return }
        handing = true
        defer { handing = false }
        for mark in store.waiting {
            do {
                try await relay.mark(id: mark.id, at: mark.at)
            } catch RelayError.server(400, _) {
                // A time it will never take.
                LinkJournal.note("the relay would not take a marked moment")
            } catch { return }
            try? store.remove(mark.id)
        }
    }

    /// The moments marked on a day, with what was being said at each.
    func day(_ day: Date) async throws -> [MarkedMoment] {
        let start = Calendar.current.startOfDay(for: day)
        let end = Calendar.current.date(byAdding: .day, value: 1, to: start) ?? start + 86_400
        guard !BrainMode.isPhone else {
            return try store.between(start, end, text: try? KeptRunner.shared.text(), media: true, phrase: PhoneBrain.shared.setup.mind(phrase: AssistantName.typedPhrase()).phrase)
        }
        await handOver()
        // Those the relay has not taken show with their time.
        let waiting = store.waiting.filter { $0.at >= start && $0.at < end }.map { MarkedMoments.shown($0) }
        guard let relay = Relay.current else { return waiting }
        return (try await relay.marked(on: MemoryDates.key(day)) + waiting).sorted { $0.date < $1.date }
    }

    func delete(_ mark: MarkedMoment) async throws {
        if BrainMode.isPhone || store.waiting.contains(where: { $0.id == mark.id }) { return try store.remove(mark.id) }
        guard let relay = Relay.current else { throw RelayError.badURL }
        try await relay.unmark(mark.id)
    }
}

/// One marked moment: its time, the note said with it, and what was being said.
struct MarkedMomentRow: View {
    let mark: MarkedMoment

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            Text(mark.clock).font(Theme.readout(.subheadline)).foregroundStyle(Theme.signal).frame(width: 52, alignment: .leading)
            VStack(alignment: .leading, spacing: 4) {
                if let note = mark.note, !note.isEmpty {
                    Text(note).font(.body.weight(.semibold)).foregroundStyle(.white).fixedSize(horizontal: false, vertical: true)
                }
                Text(mark.words.isEmpty ? "No text is kept from then." : mark.words)
                    .font(.subheadline).foregroundStyle(Theme.dim).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// "Marked", in a day of Memory. Nothing at all on a day without one.
struct MarkedMomentsPanel: View {
    let marks: [MarkedMoment]
    let delete: (MarkedMoment) -> Void

    var body: some View {
        if !marks.isEmpty {
            GroupName("Marked")
            Panel {
                ForEach(Array(marks.enumerated()), id: \.element.id) { index, mark in
                    if index > 0 { Rule() }
                    HStack(alignment: .top, spacing: 8) {
                        MarkedMomentRow(mark: mark)
                        Menu {
                            Button("Delete this mark", role: .destructive) { delete(mark) }
                        } label: {
                            Image(systemName: "ellipsis").foregroundStyle(Theme.dim).frame(width: 44, height: 44)
                        }
                        .accessibilityLabel("More for the mark at \(mark.clock)")
                    }
                }
            }
        }
    }
}
