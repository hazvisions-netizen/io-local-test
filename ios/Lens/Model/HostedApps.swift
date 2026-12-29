import CryptoKit
import Foundation
import Observation
import UniformTypeIdentifiers

/// The apps the owner has put into Lens for the glasses: their files, what each was allowed,
/// and the one that is running. An app comes from a file on this phone or from the owner's own
/// desktop; Lens fetches none from anywhere else, and asks no store for any.
@MainActor @Observable
final class HostedApps {
    static let shared = HostedApps()

    /// What the owner allowed one app. It belongs to the very file it was given for: another
    /// file under the same name starts with nothing.
    struct Allowed: Codable, Equatable {
        var file: String
        var hosts: Set<String> = []
        var calendar = false
    }

    struct App: Identifiable, Equatable {
        var package: HostedPackage
        var allowed: Allowed
        nonisolated var id: String { package.id }
    }

    struct OnDesktop: Codable, Sendable, Equatable { var name: String, size: Int }

    private(set) var apps: [App] = []
    private(set) var state: HostedRunner.State = .none
    /// Why an app last stopped, by package.
    private(set) var trouble: [String: String] = [:]
    /// Something to say about the last file opened.
    var message: String?
    /// A file was opened from outside Lens: show the page.
    var showPage = false

    nonisolated static let fileType = UTType(filenameExtension: "rpk") ?? .data
    private static let allowedKey = "hostedAppsAllowed"
    private let folder: URL
    private let calendar = NextEntries()
    private var runner: HostedRunner?
    private var running: Task<Void, Never>?

    private init() {
        folder = URL.applicationSupportDirectory.appending(path: "HostedApps", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let kept = UserDefaults.standard.data(forKey: Self.allowedKey).flatMap { try? JSONDecoder().decode([String: Allowed].self, from: $0) } ?? [:]
        for file in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] where file.pathExtension == "rpk" {
            guard let data = try? Data(contentsOf: file), let package = try? HostedPackage(data) else { continue }
            let hash = Self.hash(data)
            let allowed = kept[package.id].flatMap { $0.file == hash ? $0 : nil } ?? Allowed(file: hash)
            apps.append(App(package: package, allowed: allowed))
        }
        sort()
    }

    // MARK: Putting apps in and out

    /// Take in a file chosen or shared on this phone.
    func open(_ url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            // Not read whole before it is known to be small enough.
            let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard size <= HostedPackage.maxFileBytes else { throw HostedPackage.Problem(words: "The file is over 4 MB, more than an app may be.") }
            try add(Data(contentsOf: url))
        } catch { message = error.localizedDescription }
        // iOS copies a shared file into Lens's Inbox, and it is Lens that has to clear it away.
        if url.deletingLastPathComponent().lastPathComponent == "Inbox" { try? FileManager.default.removeItem(at: url) }
    }

    func onDesktop() async throws -> [OnDesktop] {
        guard let relay = Relay.current else { throw RelayError.badURL }
        return try await relay.hostedApps()
    }

    func fetch(_ app: OnDesktop) async {
        do {
            guard let relay = Relay.current else { throw RelayError.badURL }
            try add(await relay.hostedApp(app.name))
        } catch { message = error.localizedDescription }
    }

    private func add(_ data: Data) throws {
        let package = try HostedPackage(data)
        let old = apps.firstIndex { $0.id == package.id }
        guard old != nil || apps.count < HostedWire.maxApps else {
            throw HostedPackage.Problem(words: "The glasses list \(HostedWire.maxApps) apps at most. Remove one first.")
        }
        let hash = Self.hash(data)
        if let old, apps[old].allowed.file == hash {
            message = "\(package.name) is already here."
            return
        }
        try data.write(to: file(package.id), options: .atomic)
        if let old { apps.remove(at: old) }
        apps.append(App(package: package, allowed: Allowed(file: hash)))
        trouble[package.id] = nil
        message = "\(package.name) \(old == nil ? "added" : "replaced; what it was allowed has been cleared")."
        LinkJournal.note("app \(package.id) \(package.version): \(old == nil ? "added" : "replaced")")
        sort()
        changed()
    }

    func remove(_ id: String) {
        try? FileManager.default.removeItem(at: file(id))
        apps.removeAll { $0.id == id }
        trouble[id] = nil
        changed()
    }

    func allow(_ id: String, host: String, _ on: Bool) {
        change(id) { if on { $0.hosts.insert(host) } else { $0.hosts.remove(host) } }
        LinkJournal.note("app \(id): \(host) \(on ? "approved" : "no longer approved")")
    }

    func allowCalendar(_ id: String, _ on: Bool) { change(id) { $0.calendar = on } }

    private func change(_ id: String, _ how: (inout Allowed) -> Void) {
        guard let at = apps.firstIndex(where: { $0.id == id }) else { return }
        how(&apps[at].allowed)
        changed()
    }

    private func file(_ id: String) -> URL { folder.appending(path: id + ".rpk") }
    private func sort() { apps.sort { $0.package.name.localizedStandardCompare($1.package.name) == .orderedAscending } }
    private static func hash(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    private func changed() {
        if let data = try? JSONEncoder().encode(Dictionary(uniqueKeysWithValues: apps.map { ($0.id, $0.allowed) })) {
            UserDefaults.standard.set(data, forKey: Self.allowedKey)
        }
        offer()
    }

    // MARK: On the glasses

    /// The calendar entries Lens has read anyway for the dashboard, for apps allowed to see them.
    func keep(_ entries: [HostedSandbox.Entry]) { calendar.set(entries) }

    func connected(_ session: GlassesSession) {
        running?.cancel()
        let runner = HostedRunner(session: session, note: { LinkJournal.note($0) }) { state in
            Task { @MainActor in HostedApps.shared.now(state) }
        }
        self.runner = runner
        running = Task { await runner.run() }
        offer()
    }

    /// The link ended, and the app with it.
    func disconnected() {
        running?.cancel()
        (running, runner, state) = (nil, nil, .none)
    }

    private func now(_ state: HostedRunner.State) {
        self.state = state
        switch state {
        case .running(let id): trouble[id] = nil
        case .stopped(let id, let why): trouble[id] = why
        default: break
        }
    }

    private func offer() {
        guard let runner else { return }
        let calendar = calendar
        let next: @Sendable (Int) -> [HostedSandbox.Entry] = { calendar.next($0) }
        var offers: [HostedRunner.App] = []
        for (at, app) in apps.enumerated() {
            let package = app.package
            let sees = package.wantsCalendar && app.allowed.calendar
            offers.append(.init(
                offer: .init(id: UInt16(at + 1), icon: HostedCanvas.iconID(package.icon) ?? 0, name: package.name),
                package: package, grants: .init(hosts: app.allowed.hosts, calendar: sees ? next : nil)
            ))
        }
        Task { await runner.offer(offers) }
    }
}

/// The next calendar entries, set by the dashboard feed and read from an app's own queue.
private final class NextEntries: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [HostedSandbox.Entry] = []
    func set(_ new: [HostedSandbox.Entry]) { lock.withLock { entries = new } }
    func next(_ count: Int) -> [HostedSandbox.Entry] {
        let now = Date().timeIntervalSince1970 * 1000
        return Array(lock.withLock { entries }.filter { $0.end > now }.prefix(count))
    }
}
