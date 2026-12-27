import SwiftUI

/// The glasses, day to day: whether they are connected, what reaches them, and how the picture
/// sits. Installing firmware and reading their log are under Maintenance.
struct GlassesView: View {
    @Environment(GlassesLink.self) private var link
    @State private var settings = GlassesSettings()
    @State private var picture: GlassesLink.Picture?
    @State private var settingsState: GlassesSettingsState?
    @State private var problem: String?
    @State private var saving = false
    /// Something changed while the last change was still being sent.
    @State private var again = false

    @Environment(DashboardFeed.self) private var feed
    @State private var spoken = PhoneMicrophone.spokenLanguage
    @State private var micReady = PhoneMicrophone.keepReady

    /// The pages reached from here. They are named so the one that is open stays open, with
    /// whatever it is in the middle of, when the phone is folded or unfolded.
    enum Page: Hashable { case notifications, maintenance }
    @State private var path: [Page] = []

    var body: some View {
        FoldSplit {
            // Open: how the glasses are, and the pages to choose from, on the near side of the fold.
            NavigationStack {
                Screen {
                    glance
                    Panel {
                        pick(nil, symbol: "slider.horizontal.3", title: "Controls", detail: "The picture, translation and the microphone")
                        Rule()
                        pick(.notifications, symbol: "bell.badge", title: "Phone notifications", detail: link.notifications.on ? "On" : "Off")
                        Rule()
                        pick(.maintenance, symbol: "wrench.and.screwdriver", title: "Maintenance", detail: "Firmware and the glasses' log")
                    }
                }
                .navigationTitle("Glasses")
                .refreshable { await load() }
            }
        } main: { open in
            NavigationStack(path: $path) {
                Screen {
                    if !open { glance }

                    Panel {
                        if !open {
                            NavigationLink(value: Page.notifications) {
                                RowLabel(symbol: "bell.badge", title: "Phone notifications",
                                         detail: link.notifications.on ? "On" : "Off")
                            }
                            .buttonStyle(.plain)
                            Rule()
                        }
                        Toggle(isOn: Binding(get: { link.confirmBeforeSending }, set: { link.confirmBeforeSending = $0 })) {
                            RowLabel(symbol: "hand.tap", title: "Press to send what I say",
                                     detail: link.confirmBeforeSending ? "It waits on the glasses until you press" : "Sent after three seconds; turn the crown to cancel",
                                     leads: false)
                        }
                    }

                    controls

                    if !open {
                        NavigationLink(value: Page.maintenance) {
                            Panel { RowLabel(symbol: "wrench.and.screwdriver", title: "Maintenance", detail: "Firmware and the glasses' log") }
                        }
                        .buttonStyle(.plain)
                        .padding(.top, 10)
                    }
                }
                .navigationTitle(open ? "Controls" : "Glasses")
                .navigationDestination(for: Page.self) { page in
                    Group {
                        switch page {
                        case .notifications: NotificationsView()
                        case .maintenance: MaintenanceView()
                        }
                    }
                    // Open, the page is chosen across the fold, so there is nothing to go back to.
                    .navigationBarBackButtonHidden(open)
                }
                .task { await load() }
                .onChange(of: link.connected) { _, _ in Task { await load() } }
                .refreshable { await load() }
            }
        }
    }

    /// One of the pages, picked from the near side of an open phone.
    private func pick(_ page: Page?, symbol: String, title: String, detail: String) -> some View {
        let chosen = path.first == page
        return Button {
            path = page.map { [$0] } ?? []
        } label: {
            RowLabel(symbol: symbol, title: title, detail: detail, leads: !chosen)
                .overlay(alignment: .trailing) {
                    if chosen {
                        Image(systemName: "checkmark").font(.footnote.weight(.bold)).foregroundStyle(Theme.signal)
                            .accessibilityHidden(true)
                    }
                }
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }

    /// The glasses at a glance: what they show now, whether they are connected and their battery.
    @ViewBuilder
    private var glance: some View {
        if let problem {
            Panel { ProblemBanner(text: problem) { Task { await load() } } }
        }

        LensDisplay(live: link.connected, weather: weather, next: next, foot: foot)

        Panel {
            HStack(spacing: 12) {
                Circle().fill(link.connected ? Theme.signal : Theme.dim).frame(width: 9, height: 9)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(state.0).font(Theme.heading)
                    if !state.1.isEmpty { Text(state.1).font(.footnote).foregroundStyle(Theme.dim) }
                }
                Spacer(minLength: 8)
                if link.connected, let battery = link.battery {
                    Label("\(battery)%", systemImage: battery <= 20 ? "battery.25" : "battery.75")
                        .font(Theme.readout(.subheadline))
                        .foregroundStyle(battery <= 20 ? Theme.alarm : Theme.signal)
                        .accessibilityLabel("Battery \(battery) percent")
                }
            }
            .accessibilityElement(children: .combine)
            Rule()
            Toggle("Connect from this phone", isOn: Binding(get: { link.enabled }, set: { link.enabled = $0 }))
            if !link.enabled {
                Text("Off: your desktop keeps the connection, and Lens changes settings through it.")
                    .font(.footnote).foregroundStyle(Theme.dim).padding(.top, 8)
            }
        }
    }

    /// What the glasses do with speech and how the picture sits.
    @ViewBuilder
    private var controls: some View {
        Panel {
            // Beside its name where there is room; under it in a narrow pane or at a large text size.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 14) {
                    translateName
                    Spacer(minLength: 8)
                    translatePicker
                }
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 14) { translateName }
                    translatePicker.padding(.leading, 28)
                }
            }
            .onChange(of: spoken) { _, now in PhoneMicrophone.spokenLanguage = now }
            Text("Naming the language makes translation quicker and more accurate. English shows what is said as captions. It applies the next time you start Translate on the glasses.")
                .font(.footnote).foregroundStyle(Theme.dim).padding(.top, 8)
        }

        Panel {
            Toggle(isOn: $micReady) {
                RowLabel(symbol: "mic", title: "Keep the microphone ready", leads: false)
            }
            .onChange(of: micReady) { _, now in PhoneMicrophone.keepReady = now }
            if PhoneMicrophone.endedLens {
                Text("Not being held: Lens closed unexpectedly the last time it took the microphone. Switch it on to try again.")
                    .font(.footnote).foregroundStyle(Theme.alarm).padding(.top, 8)
            }
            Text("Ask and Translate then start from the glasses with the phone locked. Your iPhone shows the orange microphone dot the whole time and uses more battery. Nothing is kept or sent until you start something on the glasses.")
                .font(.footnote).foregroundStyle(Theme.dim).padding(.top, 8)
        }

        GroupName("Display")
        Panel {
            if link.enabled && !link.connected {
                Text("Connect the glasses to change how the picture sits.").foregroundStyle(Theme.dim)
            } else {
                display
            }
        }
        if link.connected {
            Text("Changes reach the glasses as you make them. Setting a brightness turns off automatic brightness.")
                .font(.footnote).foregroundStyle(Theme.dim).padding(.horizontal, 6)
        }
    }

    @ViewBuilder
    private var translateName: some View {
        Image(systemName: "translate").font(.body.weight(.medium)).foregroundStyle(Theme.signal).frame(width: 26)
            .accessibilityHidden(true)
        Text("Translate from").fixedSize()
    }

    private var translatePicker: some View {
        Picker("Translate from", selection: $spoken) {
            Text("Any language").tag("auto")
            Text("English (captions)").tag("en")
            Text("German").tag("de")
            Text("German and English, both ways").tag("de-en")
            Text("Hindi").tag("hi")
            Text("Marathi").tag("mr")
            Text("French").tag("fr")
            Text("Spanish").tag("es")
            Text("Italian").tag("it")
        }
        .labelsHidden()
        .fixedSize()
    }

    /// Connected or not, in a few words, and why not.
    private var state: (String, String) {
        switch link.state {
        case .connected: ("Connected", link.firmware.map { "Firmware \($0)" } ?? "")
        case .searching: ("Looking for the glasses", "Keep them nearby and awake.")
        case .waiting(let reason): ("Not connected", reason)
        case .off: ("Not connected", "This phone is not asked to connect.")
        }
    }

    private var weather: String {
        guard let now = feed.shown?.weather else { return "" }
        return "\(now.temperature)\u{b0} \(now.condition)"
    }

    private var next: String {
        let coming = (feed.shown?.events ?? []).first { !$0.allDay && (ISO8601DateFormatter.relay.date(from: $0.start) ?? .distantPast) > Date() }
        guard let coming, let at = ISO8601DateFormatter.relay.date(from: coming.start) else { return "Nothing next on the calendar" }
        return "\(at.formatted(date: .omitted, time: .shortened))  \(coming.title)"
    }

    private var foot: String {
        link.connected ? "On the glasses now" : "Shown when the glasses connect"
    }

    @ViewBuilder
    private var display: some View {
        if let current = picture {
            NamedSlider(
                title: "Brightness",
                value: Binding(get: { Double(current.brightness) }, set: { picture?.brightness = Int($0.rounded()) }),
                range: 10...255, shown: "\(Int((Double(current.brightness) / 255 * 100).rounded()))%",
                low: "sun.min", high: "sun.max", done: apply
            )
            Rule()
            if let row = current.row {
                NamedSlider(
                    title: "Screen height",
                    value: Binding(get: { Double(60 - row) }, set: { picture?.row = 60 - Int($0.rounded()) }),
                    range: 0...60, step: 2, shown: row > 40 ? "Low" : (row < 20 ? "High" : "Middle"),
                    low: "arrow.down.to.line", high: "arrow.up.to.line", done: apply
                )
                Rule()
            }
            VStack(alignment: .leading, spacing: 10) {
                Text("Picture distance")
                Picker("Picture distance", selection: Binding(
                    get: { current.distance },
                    set: { picture?.distance = $0; apply() }
                )) {
                    Text("Near").tag(0)
                    Text("Middle").tag(1)
                    Text("Far").tag(2)
                }
                .pickerStyle(.segmented)
            }
            Rule()
        }
        NamedSlider(
            title: "Look up to wake",
            value: Binding(get: { Double(settings.headUpAngle) }, set: { settings.headUpAngle = Int($0.rounded()) }),
            range: 0...60, shown: "\(settings.headUpAngle)\u{b0}",
            low: "arrow.down.right", high: "arrow.up.right", done: apply
        )
        if !link.enabled {
            // Through the desktop nothing is sent until asked.
            Button {
                Task { await save() }
            } label: {
                if saving { ProgressView().tint(.black).accessibilityLabel("Saving") } else { Text("Save") }
            }
            .buttonStyle(SignalButton())
            .disabled(saving || settingsState == nil)
            .padding(.top, 18)
            Text("Your desktop passes these on the next time it reaches the glasses.")
                .font(.footnote).foregroundStyle(Theme.dim).padding(.top, 10)
        }
    }

    /// With the phone connected a change is sent as soon as it is made.
    private func apply() {
        guard link.connected else { return }
        Task { await save() }
    }

    private func load() async {
        problem = nil
        if link.enabled {
            // The phone has the glasses' one Bluetooth connection, so the desktop is not asked to use it.
            if link.connected, let current = try? await link.readSettings() { settings = current }
            picture = link.connected ? try? await link.readPicture() : nil
            return
        }
        guard let relay = Relay.current else {
            problem = RelayError.badURL.localizedDescription
            return
        }
        do {
            let state = try await relay.glassesSettings()
            settings = state.settings
            settingsState = state
        } catch {
            problem = (error as? RelayError)?.localizedDescription ?? error.localizedDescription
        }
    }

    private func save() async {
        guard !saving else {
            again = true
            return
        }
        saving = true
        defer {
            saving = false
            if again {
                again = false
                Task { await save() }
            }
        }
        problem = nil
        do {
            if link.enabled {
                let saved = try await link.write(settings, picture: picture)
                settings = saved.0
                picture = saved.1
                return
            }
            guard let relay = Relay.current else { throw RelayError.badURL }
            let state = try await relay.updateGlassesSettings(settings)
            settings = state.settings
            settingsState = state
        } catch {
            problem = (error as? RelayError)?.localizedDescription ?? error.localizedDescription
        }
    }
}
