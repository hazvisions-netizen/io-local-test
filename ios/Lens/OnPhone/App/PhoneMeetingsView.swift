import SwiftUI

/// The meetings kept on this iPhone.
struct PhoneMeetingsView: View {
    @State private var meetings = PhoneMeetings.shared

    var body: some View {
        List {
            if let problem = meetings.problem { ProblemBanner(text: problem) }
            ForEach(meetings.list) { one in
                NavigationLink { PhoneMeetingView(id: one.id) } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(one.title).font(.body.weight(.semibold))
                        Text(one.started.formatted(date: .abbreviated, time: .shortened) + meetings.state(one)).font(Theme.readout(.caption)).foregroundStyle(Theme.dim)
                    }
                    .padding(.vertical, 4)
                }
                .listRowBackground(Theme.surface)
                .deleteDisabled(one.id == meetings.recording)
            }
            .onDelete { offsets in for id in offsets.map({ meetings.list[$0].id }) { meetings.delete(id) } }
        }
        .overlay {
            if meetings.list.isEmpty, meetings.problem == nil {
                ContentUnavailableView("No meetings yet", systemImage: "list.bullet.rectangle",
                                       description: Text("Meetings you record appear here, each with its write-up and what was said. They stay on this iPhone. The write-up of each day needs your own relay."))
            }
        }
        .onBackdrop()
        .navigationTitle("Meetings")
        .onAppear { meetings.open(); meetings.work() }
    }
}

extension PhoneMeetings {
    /// How far it is, to stand after its date.
    func state(_ one: KeptMeeting) -> String {
        if one.id == recording { return ", recording" }
        if one.id == writing { return ", being written up" }
        return one.written == nil ? ", not written up yet" : ""
    }
}

struct PhoneMeetingView: View {
    let id: String
    @State private var meetings = PhoneMeetings.shared
    @State private var showTranscript = false
    @State private var asking = false
    @State private var problem: String?
    @State private var marks: [MarkedMoment] = []
    @Environment(\.dismiss) private var dismiss

    private var apple: Bool { PhoneBrain.shared.setup.phone?.missing == nil }

    var body: some View {
        ScrollView {
            if let one = meetings.list.first(where: { $0.id == id }) {
                VStack(alignment: .leading, spacing: 16) {
                    state(one)
                    let shown = one.shown
                    if let writeUp = one.writeUp, !writeUp.isEmpty {
                        WriteUpView(writeUp: writeUp, segments: shown.segments) { at in
                            Task { if await !meetings.remind(id, at) { problem = "Not added: allow Reminders for Lens in the phone's Settings." } }
                        }
                    }
                    MarkedMomentsPanel(marks: marks) { mark in
                        do { try MomentsRunner.shared.store.remove(mark.id) } catch { problem = "Lens could not write to its own storage on this phone." }
                        look()
                    }
                    if !shown.segments.isEmpty {
                        DisclosureGroup("Transcript", isExpanded: $showTranscript) { TranscriptText(segments: shown.segments).padding(.top, 8) }
                    }
                }
                .padding()
            }
        }
        .background(Backdrop())
        .navigationTitle(meetings.list.first { $0.id == id }?.title ?? "Meeting")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let one = meetings.list.first(where: { $0.id == id }), id != meetings.recording {
                if !one.summary.isEmpty { ShareLink(item: one.shared(marks)) }
                Button("Delete", systemImage: "trash", role: .destructive) { asking = true }
            }
        }
        .confirmationDialog("Delete this meeting?", isPresented: $asking, titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                meetings.delete(id)
                dismiss()
            }
        } message: { Text(PhoneMeetingsSection.gone) }
        .onAppear { meetings.open(); look() }
        .onChange(of: meetings.list) { look() }
    }

    private func look() {
        guard let one = meetings.list.first(where: { $0.id == id }) else { return }
        marks = (try? MomentsRunner.shared.store.during(one, phrase: PhoneBrain.shared.setup.mind(phrase: AssistantName.typedPhrase()).phrase)) ?? []
    }

    @ViewBuilder
    private func state(_ one: KeptMeeting) -> some View {
        if let problem { ProblemBanner(text: problem) }
        if one.id == meetings.recording {
            Text("Being recorded. It is written up when you stop it.").foregroundStyle(Theme.dim)
        } else if one.id == meetings.writing {
            HStack(spacing: 10) {
                ProgressView()
                Text(PhoneBrain.shared.setup.usesAccount ? "Being written up." : "Being written up on this iPhone. Keep Lens open: a long meeting takes some minutes.").foregroundStyle(Theme.dim)
            }
        } else if one.written == nil {
            Text(one.problem ?? meetings.problem ?? "Not written up yet. The sound that is left is turned into text first.").foregroundStyle(Theme.dim)
            again(one)
        } else {
            if one.lines.isEmpty { Text("Nothing was heard in this meeting.").foregroundStyle(Theme.dim) }
            else if one.writeUp?.isEmpty != false { Text("Nothing in it could be written up with where it was said.").foregroundStyle(Theme.dim) }
            if one.stale != nil { Text(one.problem ?? "Some of it came late from the glasses. It is written up afresh when all of that is here.").font(.footnote).foregroundStyle(Theme.dim) }
            if one.by == .phone { Text("Written up by Apple's model on this iPhone. It is a small one: look at the lines it is from before you rely on it.").font(.footnote).foregroundStyle(Theme.dim) }
            if one.by == .phone, PhoneBrain.shared.setup.usesAccount { again(one) }
        }
        if let missed = one.missed, missed > 0 { Text("\(Int(missed.rounded())) seconds of sound could not be turned into text.").font(.footnote).foregroundStyle(.orange) }
    }

    @ViewBuilder
    private func again(_ one: KeptMeeting) -> some View {
        let account = PhoneBrain.shared.setup.usesAccount
        if account { Button(one.written == nil ? "Write it up now" : "Write it up with your AI key") { meetings.writeNow(id, apple: false) }.buttonStyle(QuietButton()) }
        if apple, one.written == nil { Button(account ? "Write it up with Apple's model" : "Write it up now") { meetings.writeNow(id, apple: true) }.buttonStyle(QuietButton()) }
    }
}

/// The last meeting, on the Record page.
struct PhoneMeetingLatest: View {
    @State private var meetings = PhoneMeetings.shared

    var body: some View {
        if let last = meetings.list.first, last.id != meetings.recording, last.started > Date() - 86_400 {
            NavigationLink { PhoneMeetingView(id: last.id) } label: {
                Panel {
                    RowLabel(symbol: "doc.text", title: last.title,
                             detail: last.id == meetings.writing ? "Being written up" : last.written != nil ? "The write-up is ready" : last.problem ?? "Not written up yet")
                }
            }
            .buttonStyle(.plain)
        }
    }
}

/// In Settings: what becomes of meetings, and deleting them.
struct PhoneMeetingsSection: View {
    static let gone = "It cannot be brought back. What was added to Reminders stays there. Text the glasses kept while this iPhone was away is also under \u{201C}Text on this iPhone\u{201D}."
    @State private var meetings = PhoneMeetings.shared
    @State private var asking = false

    var body: some View {
        Section {
            NavigationLink { PhoneMeetingsView() } label: { LabeledContent("Meetings on this iPhone", value: "\(meetings.list.count)") }
            if meetings.list.contains(where: { $0.id != meetings.recording }) { Button("Delete all meetings", role: .destructive) { asking = true } }
        } header: {
            Text("Meetings")
        } footer: {
            Text("""
                A meeting you start in the Record tab is turned into text on this iPhone. The sound is deleted once its text is there. The text and the write-up stay on this iPhone until you delete them, and are in no backup.

                With an AI key, the text of the meeting is sent to your provider once, when the meeting is over, and again if part of it comes late from the glasses. It counts towards your limit below. Without a key, Apple's model writes it up on this iPhone and nothing is sent. That model is small: it reads a long meeting in parts of a few minutes, and can miss a decision, or who took on a task. Lines it gives no place in the transcript for are left out.
                """)
        }
        .onAppear { meetings.open() }
        .confirmationDialog("Delete all meetings on this iPhone?", isPresented: $asking, titleVisibility: .visible) {
            Button("Delete", role: .destructive) { meetings.deleteAll() }
        } message: { Text(Self.gone) }
    }
}

/// With a relay in use: the way to the meetings that were kept on this iPhone before.
struct PhoneMeetingsLeft: View {
    @State private var meetings = PhoneMeetings.shared

    var body: some View {
        Section { if !meetings.list.isEmpty { NavigationLink("Meetings on this iPhone") { PhoneMeetingsView() } } }
            .onAppear { meetings.open() }
    }
}
