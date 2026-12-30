import Foundation
import Observation
import SwiftUI
import UIKit

/// Joins `KeptSound` to the glasses and to the rest of the app: what they kept while the phone was away becomes text here, when
/// Lens works without a relay.
@MainActor
@Observable
final class KeptRunner {
    static let shared = KeptRunner()

    private(set) var state = KeptState()
    /// Why the text cannot be kept on this phone, if so.
    private var broken: String?
    /// One line for Settings, when there is something the wearer should know.
    var problem: String? { broken ?? state.problem }

    @ObservationIgnored private var opened: KeptText?
    @ObservationIgnored private var sound: KeptSound?

    private init() { UIDevice.current.isBatteryMonitoringEnabled = true }

    /// The text kept on this phone. Tried again each time: before the first unlock after a restart it cannot be opened.
    func text() throws -> KeptText {
        if let opened { return opened }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
        do {
            let made = try KeptText(folder: base.appendingPathComponent("heard", isDirectory: true))
            (opened, broken) = (made, nil)
            return made
        } catch {
            broken = KeptText.broken.words
            throw KeptText.broken
        }
    }

    func add(_ line: KeptText.Line) {
        do {
            try text().add(line)
            if line.heard != nil { try text().judgeMedia(at: line.at, by: MediaHere.ear) }
        } catch { LinkJournal.note("a line of text could not be kept on this phone") }
    }

    /// A new connection, before anything is read over it: what was heard as it came is not to come again.
    func connected(_ store: GlassesAudio.Store) {
        guard let had = store.heardLive() else { return }
        try? text().heardLive(GlassesAudio.Store.key(had.boot), had.runs)
    }

    /// One look at what waits, on the glasses and from them on the phone, and as much of it as may be done now.
    func work(_ session: GlassesSession, _ store: GlassesAudio.Store) async {
        guard let text = try? text() else { return }
        let sound = sound ?? make(text)
        self.sound = sound
        let rules = KeptRules(
            done: { try text.isDone(GlassesAudio.Store.key($0), $1) },
            leaveOut: { from, to in await MainActor.run { ListeningPause.shared.covered(from: from, to: to) && !PhoneMeetings.shared.covers(from, to) } },
            pause: { try await sound.giveWay() },
            offset: { store.memory.offsets[GlassesAudio.Store.key($0)] })
        // What went to the relay, or waits for it on this phone, does not come from the glasses once more.
        var fromGlasses = rules
        fromGlasses.done = { try store.passed.contains($0, $1) || rules.done($0, $1) }
        let glasses = GlassesKept(reader: KeptOnGlasses(session, fromGlasses), store: store), phone = PhoneKept(reader: KeptOnPhone(store: store, rules: rules))
        // Without the screen on, iOS gives Lens only moments: a little longer is asked for.
        var grace = UIBackgroundTaskIdentifier.invalid
        func end() {
            guard grace != .invalid else { return }
            UIApplication.shared.endBackgroundTask(grace)
            grace = .invalid
        }
        grace = UIApplication.shared.beginBackgroundTask(withName: "Kept sound") { MainActor.assumeIsolated { end() } }
        defer { end() }
        await sound.work([glasses, phone]) {
            let there = try await GlassesStorage.amount(session)
            return KeptAmount(seconds: Double(there.blocks + store.waiting().count) * GlassesAudio.blockSeconds, full: there.full)
        }
    }

    private func make(_ text: KeptText) -> KeptSound {
        let brain = PhoneBrain.shared
        return KeptSound(.init(
            recogniser: { try await PhoneBrain.recogniser($0) },
            settings: { brain.setup.mind(phrase: PhoneBrain.shared.setup.mind(phrase: AssistantName.typedPhrase()).phrase) },
            live: brain.live,
            talking: { await GlassesEars.shared.ears.moment.spoke },
            charging: { await MainActor.run { [.charging, .full].contains(UIDevice.current.batteryState) } },
            locked: { await MainActor.run { !UIApplication.shared.isProtectedDataAvailable } },
            here: { BrainMode.isPhone },
            listening: { await MainActor.run { ListeningConsent.agreed() && (ProactiveCards.shared.on || PhoneMeetings.shared.wantsKept) } },
            scene: { await MediaHere.scene($0, $1) }, media: LensDefaults.leaveOutMedia.value() ? MediaHere.ear : nil,
            told: { state in await MainActor.run { KeptRunner.shared.state = state; PhoneMeetings.shared.takeLate() } }), text: text)
    }
}

private struct GlassesKept: KeptSource {
    let reader: KeptOnGlasses
    let store: GlassesAudio.Store
    func next() async throws -> KeptStretch? { try await reader.next().map(KeptStretch.init) }
    func letGo(_ stretch: KeptStretch) async throws {
        guard let boot = UInt32(stretch.start, radix: 16) else { return }
        // So that a relay set up before the glasses could forget it is not sent it as new.
        store.pass(boot, [stretch.blocks])
        try await reader.letGo(boot, stretch.blocks)
    }
}

private struct PhoneKept: KeptSource {
    let reader: KeptOnPhone
    func next() async throws -> KeptStretch? { try await reader.next().map(KeptStretch.init) }
    func letGo(_ stretch: KeptStretch) async throws {
        guard let boot = UInt32(stretch.start, radix: 16) else { return }
        reader.letGo(boot, stretch.blocks)
    }
}

private extension KeptStretch {
    init(_ piece: KeptPiece) {
        self.init(start: GlassesAudio.Store.key(piece.boot), blocks: piece.blocks, samples: piece.samples, began: piece.began, sure: piece.sure)
    }
}

/// What is said wherever Lens tells what becomes of the text.
@MainActor
enum KeptWords {
    static var text: String {
        PhoneBrain.shared.setup.kept.keepsText == true
            ? "The text of what is heard, and of meetings, is kept on this iPhone until you delete it."
            : "The text of meetings you record, and of what the glasses heard while this iPhone was away, is kept on it until you delete it. Other text is let go."
    }
}

/// The text that is kept on this phone, a day at a time.
struct HeardTextView: View {
    @State private var day = Date()
    @State private var span: ClosedRange<Date>?
    @State private var lines: [KeptText.Line] = []
    @State private var marked: [MarkedMoment] = []
    @State private var problem: String?
    @State private var asking = false

    var body: some View {
        List {
            if let problem { Text(problem).foregroundStyle(.orange) }
            if let span {
                Section { DatePicker("Day", selection: $day, in: span.lowerBound...max(span.upperBound, Date()), displayedComponents: .date) }
                if !marked.isEmpty {
                    Section("Marked") {
                        ForEach(marked) { MarkedMomentRow(mark: $0) }
                            .onDelete { gone in
                                for one in gone { try? MomentsRunner.shared.store.remove(marked[one].id) }
                                look()
                            }
                    }
                }
                Section {
                    if lines.isEmpty { Text("Nothing on this day.").foregroundStyle(Theme.dim) }
                    ForEach(lines) { line in
                        VStack(alignment: .leading, spacing: 4) {
                            Text((line.sure ? "" : "About ") + line.at.formatted(date: .omitted, time: .shortened) + (line.late ? ", while the phone was away" : ""))
                                .font(.footnote).foregroundStyle(Theme.dim)
                            MediaLineText(text: line.text, media: line.mark.isMedia) { correct(line) }
                        }
                    }
                }
                Section { Button("Delete all of the text", role: .destructive) { asking = true } }
            } else if problem == nil {
                Text("No text is kept yet.").foregroundStyle(Theme.dim)
            }
        }
        .onBackdrop()
        .navigationTitle("Text on this iPhone")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { look(last: true) }
        .onChange(of: day) { look() }
        .onChange(of: KeptRunner.shared.state) { look() }
        .confirmationDialog("Delete all of the text on this iPhone?", isPresented: $asking, titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                Task {
                    problem = await MemoryDesk.shared.deleteAll()
                    if problem == nil { look() }
                }
            }
        } message: {
            Text("The moments you marked go with it, and what was written up of it for the briefing and the evening summary. It cannot be brought back.")
        }
    }

    /// One tap is about the stretch the line is in.
    private func correct(_ line: KeptText.Line) {
        guard let at = lines.firstIndex(of: line) else { return }
        let run = MediaRun.around(at, lines.map { ($0.at, $0.mark.isMedia) })
        do { try KeptRunner.shared.text().setMedia(!line.mark.isMedia, Set(lines[run].map(\.id)), MediaHere.ear) } catch { problem = error.localizedDescription }
        PhoneMeetings.shared.takeLate()
        look()
    }

    private func look(last: Bool = false) {
        do {
            let text = try KeptRunner.shared.text()
            let store = MomentsRunner.shared.store
            span = [try text.span(), try store.span()].compactMap { $0 }.reduce(nil) { one, other in
                one.map { min($0.lowerBound, other.lowerBound)...max($0.upperBound, other.upperBound) } ?? other
            }
            if last, let span { day = span.upperBound }
            let start = Calendar.current.startOfDay(for: day)
            let end = Calendar.current.date(byAdding: .day, value: 1, to: start) ?? start + 86_400
            lines = try text.lines(from: start, to: end, media: true)
            marked = try store.between(start, end, text: text, media: true, phrase: PhoneBrain.shared.setup.mind(phrase: AssistantName.typedPhrase()).phrase)
            problem = nil
        } catch { problem = error.localizedDescription }
    }
}
