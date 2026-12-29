import SwiftUI

/// The apps that Lens runs for the glasses: put one in, see where it came from, say what it may
/// reach, take it out.
struct HostedAppsView: View {
    @State private var store = HostedApps.shared
    @State private var feed = DashboardFeed.shared
    @State private var choosing = false
    @State private var desktop: [HostedApps.OnDesktop]?
    @State private var desktopSays: String?
    @State private var asking = false

    var body: some View {
        Form {
            if let message = store.message {
                Section { Text(message) }
            }
            if !HostedSandbox.canStopRunaways {
                Section { Text("This iOS gives Lens no way to stop an app that hangs, so apps are not run.").foregroundStyle(Theme.alarm) }
            }

            Section {
                Button("Choose a file on this phone", systemImage: "folder") { choosing = true }
                Button("Look on my desktop", systemImage: "desktopcomputer") { Task { await look() } }.disabled(asking)
                if let desktopSays { Text(desktopSays).font(.footnote).foregroundStyle(Theme.dim) }
                ForEach(desktop ?? [], id: \.name) { app in
                    Button("Add \(app.name)", systemImage: "plus") { Task { await store.fetch(app) } }
                }
            } header: { Text("Add an app") } footer: {
                Text("An app is an .rpk file. Its script runs here in Lens, and the glasses only draw what it sends. It has no network unless you allow a host below. It can never use the microphone, contacts, photos or your location. Hosts in China and hosts of RayNeo or TCL are always refused.")
            }

            ForEach(store.apps) { app in section(app) }
        }
        .onBackdrop()
        .navigationTitle("Apps")
        .fileImporter(isPresented: $choosing, allowedContentTypes: [HostedApps.fileType, .zip]) { result in
            switch result {
            case .success(let url): store.open(url)
            case .failure(let error): store.message = error.localizedDescription
            }
        }
        .onDisappear { store.message = nil }
    }

    @ViewBuilder
    private func section(_ app: HostedApps.App) -> some View {
        let package = app.package
        Section {
            LabeledContent(package.name, value: status(app.id))
            LabeledContent("Version", value: package.version)
            VStack(alignment: .leading, spacing: 2) {
                Text(package.signer.words)
                Text(package.id).font(.footnote).foregroundStyle(Theme.dim)
            }
            if let trouble = store.trouble[app.id] { Text(trouble).font(.footnote).foregroundStyle(Theme.alarm) }
            if package.wantsCalendar {
                Toggle("See my next calendar entries", isOn: Binding(get: { app.allowed.calendar }, set: { store.allowCalendar(app.id, $0) }))
                if app.allowed.calendar, !feed.calendarEnabled {
                    Text("The calendar is off in Lens's Settings, so the app gets no entries.").font(.footnote).foregroundStyle(Theme.dim)
                }
            }
            ForEach(package.hosts, id: \.self) { host in
                Toggle("Reach \(host)", isOn: Binding(get: { app.allowed.hosts.contains(host) }, set: { store.allow(app.id, host: host, $0) }))
            }
            if !package.refusedHosts.isEmpty {
                Text("It asks for \(package.refusedHosts.joined(separator: ", ")), which Lens always refuses.").font(.footnote).foregroundStyle(Theme.dim)
            }
            if !package.notOffered.isEmpty {
                Text("It asks for \(package.notOffered.joined(separator: ", ")), which Lens does not give to apps.").font(.footnote).foregroundStyle(Theme.dim)
            }
            Button("Remove \(package.name)", role: .destructive) { store.remove(app.id) }
        }
    }

    private func status(_ id: String) -> String {
        switch store.state {
        case .running(id): "On the glasses"
        case .waiting(id): "Paused"
        default: ""
        }
    }

    private func look() async {
        asking = true
        defer { asking = false }
        do {
            desktop = try await store.onDesktop()
            desktopSays = desktop?.isEmpty == true ? "Your desktop has none. They go into build/hosted there." : nil
        } catch { (desktop, desktopSays) = (nil, error.localizedDescription) }
    }
}
