import SwiftUI

/// The fields for the relay's addresses with Check and Save: on the first opening and in Settings.
struct RelayAddressFields: View {
    var saved: () -> Void = {}
    @State private var kept = RelayAddress.Pair()
    @State private var home = ""
    @State private var away = ""
    @State private var says: [String] = []
    @State private var checking = false

    var body: some View {
        field("At home", $home, prompt: "192.168.1.20:8460")
            .onAppear(perform: load)
        field("Away", $away, prompt: "relay.example:8460")
        Button(checking ? "Checking" : "Check") { Task { await check() } }
            .disabled(checking || blank)
        Button("Save") { save() }
            .disabled(blank || !changed)
        ForEach(says, id: \.self) { Text($0).font(.callout) }
    }

    private func field(_ name: String, _ typed: Binding<String>, prompt: String) -> some View {
        LabeledContent(name) {
            TextField(name, text: typed, prompt: Text(prompt))
                .multilineTextAlignment(.trailing)
                .keyboardType(.URL)
                .textContentType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.done)
                .onChange(of: typed.wrappedValue) { if changed { says = [] } }
        }
    }

    private var blank: Bool { Self.empty(home) && Self.empty(away) }
    private var changed: Bool { home != kept.home?.absoluteString ?? "" || away != kept.away?.absoluteString ?? "" }
    private static func empty(_ text: String) -> Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private func load() {
        guard blank else { return }
        show(RelayAddress.pair())
    }

    private func show(_ pair: RelayAddress.Pair) {
        kept = pair
        (home, away) = (pair.home?.absoluteString ?? "", pair.away?.absoluteString ?? "")
    }

    /// What was typed, or nil with the reason shown when one of them is no address.
    private func typed() -> RelayAddress.Pair? {
        let pair = RelayAddress.Pair(home: RelayAddress.normal(home), away: RelayAddress.normal(away))
        let wrong = [("At home", home, pair.home), ("Away", away, pair.away)].filter { !Self.empty($0.1) && $0.2 == nil }
        guard wrong.isEmpty else {
            says = wrong.map { "\($0.0): \(RelayAddress.unusable)" }
            return nil
        }
        return pair
    }

    private func check() async {
        guard let pair = typed() else { return }
        let asked = (home, away)
        checking = true
        async let near = Self.answer("At home", pair.home)
        async let far = Self.answer("Away", pair.away)
        let answers = await [near, far].compactMap { $0 }
        checking = false
        // Typed over meanwhile: the answer is about another address.
        if (home, away) == asked { says = answers }
    }

    private static func answer(_ name: String, _ url: URL?) async -> String? {
        guard let url else { return nil }
        return "\(name): \(await RelayAddress.check(url).words)"
    }

    private func save() {
        guard let pair = typed() else { return }
        ListeningConsent.addressComing()
        RelayAddress.save(pair)
        show(RelayAddress.pair())
        says = ["Saved."]
        Task { await LensApp.relaySet() }
        saved()
    }
}

/// Which address is used now, and when the relay last answered. Opening the page asks once; after that it only shows what is known.
struct RelayStandingRow: View {
    @AppStorage(RelayAddress.key) private var main = ""
    @AppStorage(RelayAddress.homeKey) private var home = ""

    var body: some View {
        TimelineView(.periodic(from: .now, by: 2)) { _ in
            let now = RelayRoute.shared.standing
            if now.place != nil {
                VStack(alignment: .leading, spacing: 2) {
                    Text(now.words)
                    Text(now.answered.map { "Last answer: \($0.formatted(date: Calendar.current.isDateInToday($0) ? .omitted : .abbreviated, time: .shortened))" } ?? "No answer yet since Lens started")
                        .font(.footnote).foregroundStyle(Theme.dim)
                }
                .accessibilityElement(children: .combine)
            }
        }
        .task(id: "\(main) \(home)") { if !main.isEmpty { await RelayRoute.shared.look() } }
    }
}

/// Asked once, as Lens first opens without an address.
struct RelayPromptView: View {
    var back: (() -> Void)?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text("Lens needs the address of your own relay.").font(Theme.heading)
                    Text("The relay is the program on your own computer that Lens talks to; it holds your AI key and your data.")
                        .foregroundStyle(Theme.dim)
                }
                Section {
                    RelayAddressFields { dismiss() }
                } footer: {
                    Text("One address is enough. Type the computer's name (its full Tailscale name, if you use Tailscale), with the port if it has one. No relay yet? Follow \u{201C}Start the relay\u{201D} in the project's README.")
                }
                Section {
                    Button("Not now") { dismiss() }
                } footer: {
                    Text("The glasses still connect over Bluetooth without a relay. You can set the address later in Settings.")
                }
            }
            .onBackdrop()
            .navigationTitle("Welcome to Lens")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { if let back { ToolbarItem(placement: .topBarLeading) { Button("Back", action: back) } } }
        }
    }
}
