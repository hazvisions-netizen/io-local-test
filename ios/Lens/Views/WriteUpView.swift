import SwiftUI

/// A write-up with its main point first. A tap on any line shows where in the transcript it is from.
struct WriteUpView: View {
    let writeUp: WriteUp
    let segments: [Segment]
    /// Puts a task into Apple Reminders. Only where the wearer does that by hand.
    var remind: ((Int) -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if !writeUp.point.isEmpty {
                Panel {
                    Text("Main point").font(Theme.label).foregroundStyle(Theme.signal).padding(.bottom, 8)
                    lines(writeUp.point, Theme.heading)
                }
            }
            list("Decisions", writeUp.decisions)
            if !writeUp.tasks.isEmpty {
                GroupName("Tasks")
                Panel {
                    ForEach(Array(writeUp.tasks.enumerated()), id: \.offset) { at, job in
                        if at > 0 { Rule() }
                        task(job, at)
                    }
                }
            }
            list("Summary", writeUp.summary)
            list("Open questions", writeUp.questions)
            Text("Tap a line to see where it was said.").font(.footnote).foregroundStyle(Theme.dim).padding(.horizontal, 6)
        }
    }

    @ViewBuilder
    private func list(_ title: String, _ shown: [WriteUp.Line]) -> some View {
        if !shown.isEmpty {
            GroupName(title)
            Panel { lines(shown, .body) }
        }
    }

    private func lines(_ shown: [WriteUp.Line], _ font: Font) -> some View {
        ForEach(Array(shown.enumerated()), id: \.offset) { at, line in
            if at > 0 { Rule() }
            source(line.spans) { Text(line.text).font(font) }
        }
    }

    private func task(_ job: WriteUp.Job, _ at: Int) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            source(job.spans) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(job.owner).foregroundStyle(job.yours ? Theme.signal : Theme.dim)
                        if !job.due.isEmpty { Text(job.due).foregroundStyle(Theme.dim) }
                    }
                    .font(Theme.label)
                    Text(job.task)
                }
            }
            if job.reminded == true {
                Label("In Reminders", systemImage: "checkmark").font(.footnote).foregroundStyle(Theme.dim)
            } else if let remind {
                Button("Add to Reminders") { remind(at) }.font(.footnote).buttonStyle(.borderless)
            }
        }
    }

    private func source(_ spans: [[String]], @ViewBuilder _ label: () -> some View) -> some View {
        NavigationLink {
            SourceView(segments: segments, spans: spans)
        } label: {
            label().multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("Shows where in the transcript it is from")
    }
}

/// The transcript, opened at the lines something was taken from.
struct SourceView: View {
    private let segments: [Segment]
    private let marked: Set<Int>

    init(segments: [Segment], spans: [[String]]) {
        self.segments = segments
        marked = Set(segments.indices.filter { WriteUp.covers(spans, segments[$0].at) })
    }

    var body: some View {
        ScrollViewReader { reader in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    if marked.isEmpty { Text("These lines are not in the transcript any more.").foregroundStyle(Theme.dim) }
                    ForEach(segments.indices, id: \.self) { at in
                        row(at).id(at)
                    }
                }
                .padding()
            }
            .task {
                // Once the page is laid out: before that there is nowhere to go to.
                try? await Task.sleep(for: .milliseconds(100))
                if let first = marked.min() { reader.scrollTo(first, anchor: UnitPoint(x: 0.5, y: 0.2)) }
            }
        }
        .background(Backdrop())
        .navigationTitle("Transcript")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func row(_ at: Int) -> some View {
        let one = segments[at], here = marked.contains(at)
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                if let when = PhoneDay.date(one.at) { Text(when, format: .dateTime.hour().minute()).foregroundStyle(Theme.dim) }
                if let speaker = one.speaker, !speaker.isEmpty { Text(speaker).foregroundStyle(Theme.signal) }
            }
            .font(Theme.readout(.caption))
            Text(one.text).font(.callout).foregroundStyle(here ? .white : Theme.dim).textSelection(.enabled)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(here ? Theme.signal.opacity(0.18) : .clear, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityValue(here ? "The write-up is from here" : "")
    }
}
