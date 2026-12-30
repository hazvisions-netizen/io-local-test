import Foundation
import Observation

/// The scripts on this iPhone, those on the glasses, and what the glasses' teleprompter is doing.
@MainActor @Observable
final class Teleprompter {
    static let shared = Teleprompter()

    private(set) var scripts: [ScriptFiles.Script] = []
    /// `nil` until these glasses have answered; those with older firmware never do.
    private(set) var state: PrompterWire.State?
    /// Where the open script is, as the glasses last said.
    private(set) var place: PrompterWire.Place?
    /// The script on its way to the glasses, and how far.
    private(set) var sending: (id: UUID, progress: Double)?
    private(set) var working = false
    var problem: String?
    /// Words that came from another app: the page opens with them.
    var arrived: ScriptFiles.Script?
    var showPage = false

    @ObservationIgnored private let files = Result { try ScriptFiles(folder: URL.applicationSupportDirectory.appending(path: "Scripts", directoryHint: .isDirectory)) }
    @ObservationIgnored private var desk: PrompterDesk?
    @ObservationIgnored private var news: Task<Void, Never>?

    init() { scripts = (try? files.get().list()) ?? [] }

    var speed: Int { place?.speed ?? state?.speed ?? PrompterWire.usualSpeed }
    var line: String { scripts.isEmpty ? "Read a text from the glasses" : scripts.count == 1 ? "1 script" : "\(scripts.count) scripts" }

    func connected(_ session: GlassesSession) {
        news?.cancel()
        (state, place) = (nil, nil)
        let desk = PrompterDesk(session: session)
        self.desk = desk
        news = Task {
            // Asked twice before they count as glasses without one.
            var known = await desk.state()
            if known == nil { known = await desk.state() }
            if Task.isCancelled { return }
            state = known
            for await now in session.prompterNews { place = now }
        }
    }

    func take(_ shared: SharedScript) {
        arrived = ScriptFiles.Script(name: ScriptFiles.name(for: shared.text), text: shared.text)
        showPage = true
    }

    // MARK: On this iPhone

    func save(_ script: ScriptFiles.Script) {
        var script = script
        script.changed = Date()
        if script.name.allSatisfy(\.isWhitespace) { script.name = ScriptFiles.name(for: script.text) }
        keep(script)
    }

    private func keep(_ script: ScriptFiles.Script) {
        do {
            let files = try files.get()
            try files.save(script)
            scripts = files.list()
        } catch { problem = error.localizedDescription }
    }

    func delete(_ script: ScriptFiles.Script) {
        do {
            let files = try files.get()
            try files.delete(script.id)
            scripts = files.list()
        } catch { problem = error.localizedDescription }
    }

    // MARK: On the glasses

    /// Where this script, as it is now, is on the glasses.
    func onGlasses(_ script: ScriptFiles.Script) -> PrompterWire.Slot? {
        guard let state, let ready = try? PrompterWire.Ready(name: script.name, text: script.text) else { return nil }
        return state.holds(ready)
    }

    /// An earlier version of it is there.
    func older(_ script: ScriptFiles.Script) -> PrompterWire.Slot? {
        guard let slot = script.slot, let there = state?.slot(slot), there.crc == script.sent else { return nil }
        return there
    }

    /// Those there that no script here is the same as, or a later version of.
    var onlyThere: [PrompterWire.Slot] {
        let here = Set(scripts.compactMap { (onGlasses($0) ?? older($0))?.id })
        return state?.slots.filter { !here.contains($0.id) } ?? []
    }

    func send(_ script: ScriptFiles.Script) async { await change { _ = try await self.put(script, $0) } }

    /// Open it on the display, sent first if it has to be. It scrolls three seconds later.
    func start(_ script: ScriptFiles.Script) async {
        await change { desk in
            let slot = try await self.put(script, desk)
            try await desk.show(slot, run: true)
        }
    }

    func remove(_ slot: Int) async { await change { try await $0.delete(slot) } }

    func run(_ on: Bool) async {
        do { try await here().run(on) } catch { problem = error.localizedDescription }
    }

    private func put(_ script: ScriptFiles.Script, _ desk: PrompterDesk) async throws -> Int {
        let ready = try PrompterWire.Ready(name: script.name, text: script.text)
        if let there = state?.holds(ready) { return there.id }
        sending = (script.id, 0)
        defer { sending = nil }
        let slot = try await desk.send(ready, in: older(script)?.id ?? 0) { done in
            Task { @MainActor in if self.sending != nil { self.sending = (script.id, done) } }
        }
        // It may have been changed here meanwhile: only where it went is noted.
        if var now = scripts.first(where: { $0.id == script.id }) {
            (now.slot, now.sent) = (slot, ready.crc)
            keep(now)
        }
        return slot
    }

    private func here() throws -> PrompterDesk {
        guard GlassesLink.shared.connected, let desk else { throw DashboardFiles.Problem(words: "The glasses are not connected.") }
        guard state != nil else { throw DashboardFiles.Problem(words: "The firmware on these glasses is too old for the teleprompter. Install a newer one under Maintenance.") }
        return desk
    }

    private func change(_ work: (PrompterDesk) async throws -> Void) async {
        guard !working else { return }
        working = true
        problem = nil
        defer { working = false }
        do {
            let desk = try here()
            defer { Task { if let now = await desk.state() { state = now } } }
            try await work(desk)
        } catch { problem = error.localizedDescription }
    }
}
