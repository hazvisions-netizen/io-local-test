import SwiftUI
import UniformTypeIdentifiers

/// Making and putting back a backup on this phone alone, in Settings, This phone.
struct LensBackupView: View {
    @Environment(GlassesLink.self) private var link
    @State private var first = ""
    @State private var again = ""
    @State private var withGlasses = true
    @State private var working: String?
    @State private var said = ""
    @State private var problem: String?
    @State private var file: BackupFile?
    @State private var saving = false
    @State private var choosing = false
    @State private var chosen: Data?
    @State private var opening = ""

    var body: some View {
        Form {
            if let working { Section { HStack(spacing: 12) { ProgressView(); Text(working) } } }
            if let problem { Section { Text(problem).foregroundStyle(.orange) } }
            if !said.isEmpty { Section { Text(said) } }
            Section {
                SecureField("Passphrase", text: $first)
                SecureField("The same again", text: $again)
                Toggle("With what only the glasses have", isOn: $withGlasses).disabled(!link.connected)
                Button("Make a backup") { make() }.disabled(working != nil || first.isEmpty || first != again)
            } header: {
                Text("Make a backup")
            } footer: {
                Text("One file, locked with the passphrase, that you keep where you like: Lens sends it nowhere. In it are your settings with the names you typed and your recent places, your dashboards, the text kept of what was heard and what was written up of each day.\n\nNot in it: meetings you recorded, moments you marked, teleprompter scripts, alarms, timers, apps you added and what they saved, the reminder lists and calendars you chose, the address of a relay, and sound that waits to become text. Your AI key is not in it: type it again on a new phone.\n\nWhat only the glasses have is their Bluetooth address, calibration, licence and pairings, about half a megabyte, which takes a few minutes with the glasses connected. Lens reads it and changes nothing on them. It cannot put it back: it is for a repair with a computer.\n\nWrite the passphrase down. Without it nobody can open the file.")
            }
            Section {
                Button(chosen == nil ? "Choose a backup" : "Choose another") { choosing = true }.disabled(working != nil)
                if chosen != nil {
                    SecureField("Its passphrase", text: $opening)
                    Button("Put it back") { putBack() }.disabled(working != nil || opening.isEmpty)
                }
            } header: {
                Text("Put one back")
            } footer: {
                Text("Its settings take the place of the ones here. Dashboards and text are added to what is here.")
            }
        }
        .onBackdrop()
        .navigationTitle("Backup")
        .navigationBarTitleDisplayMode(.inline)
        .fileExporter(isPresented: $saving, document: file, contentType: .data, defaultFilename: "Lens \(DayNotes.key(Date())).lensbackup") { result in
            file = nil
            switch result {
            case .success: (said, first, again) = ("The backup is saved.", "", "")
            case .failure(let error): problem = error.localizedDescription
            }
        }
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.data]) { result in
            do {
                let url = try result.get()
                let mine = url.startAccessingSecurityScopedResource()
                defer { if mine { url.stopAccessingSecurityScopedResource() } }
                (chosen, problem, said) = (try Data(contentsOf: url), nil, "")
            } catch { problem = error.localizedDescription }
        }
    }

    private func run(_ words: String, _ work: @escaping @MainActor () async throws -> Void) {
        (working, problem, said) = (words, nil, "")
        Task {
            do { try await work() } catch { problem = error.localizedDescription }
            working = nil
        }
    }

    private func make() {
        guard first.count >= LensBackup.shortest else {
            problem = LensBackup.Problem.short.words
            return
        }
        let passphrase = first
        run("Gathering") {
            var backup = LensBackup(made: Date())
            backup.settings = LensBackup.settings(of: .standard)
            backup.dashboards = Dictionary(try Self.dashboards().list().map { ($0.id, $0.text) }) { $1 }
            let text = try KeptRunner.shared.text()
            if let span = try text.span() {
                backup.lines = try text.lines(from: span.lowerBound, to: span.upperBound + 1, media: true).map { .init(at: $0.at, text: $0.text, sure: $0.sure, late: $0.late, mark: $0.mark == .none ? nil : $0.mark.rawValue, own: $0.own) }
            }
            backup.days = try await AheadOnPhone.mind.kept()
            if withGlasses, link.connected {
                let desk = PhoneBackupDesk(), link = link
                _ = try await GlassesBackup.run(link: { try await link.storageSession() }, desk: desk, patience: .seconds(60)) { progress in
                    Task { @MainActor in if working != nil { working = progress.waiting ? "Waiting for the glasses" : "\(progress.line), \(Int(progress.fraction * 100))%" } }
                }
                if let parts = await desk.made { backup.glasses = .init(address: await desk.address ?? "", firmware: await desk.firmware, parts: parts) }
            }
            working = "Locking it"
            let whole = backup
            file = BackupFile(data: try await Task.detached { try whole.sealed(passphrase) }.value)
            saving = true
        }
    }

    private func putBack() {
        guard let chosen else { return }
        let passphrase = opening
        run("Opening it") {
            let backup = try await Task.detached { try LensBackup.open(chosen, passphrase) }.value
            try backup.putLines(in: KeptRunner.shared.text())
            try await AheadOnPhone.mind.putBack(backup)
            let dashboards = try Self.dashboards()
            for (id, text) in backup.dashboards { _ = try dashboards.save(id, text: text) }
            backup.putSettings(in: .standard)
            (self.chosen, opening) = (nil, "")
            said = "It is back, from \(backup.made.formatted(date: .long, time: .shortened)). Close Lens now, by swiping it away, and open it again: only then does it use these settings. Then type your AI key again under This phone."
        }
    }

    private static func dashboards() throws -> DashboardFiles { try DashboardFiles(folder: URL.applicationSupportDirectory.appending(path: "Dashboards", directoryHint: .isDirectory)) }
}

private struct BackupFile: FileDocument {
    static let readableContentTypes: [UTType] = [.data]
    let data: Data
    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws { data = configuration.file.regularFileContents ?? Data() }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: data) }
}
