import SwiftUI

/// Asked once, as Lens first opens: what does the thinking, the owner's own relay or this phone.
struct FirstChoiceView: View {
    private enum Step { case choice, relay, phone }
    @Environment(\.dismiss) private var dismiss
    @State private var step = Step.choice
    @State private var problem: String?

    var body: some View {
        switch step {
        case .choice:
            NavigationStack {
                Form {
                    Section {
                        Text("What should think for Lens?").font(Theme.heading)
                        Text("Lens turns what your glasses hear into answers, translations and reminders. That can be done in one of two places. You can change it later in Settings, and nothing is lost by it.")
                            .foregroundStyle(Theme.dim)
                    }
                    Section {
                        choice("iphone", "On this phone", "Nothing else to set up. Use your own AI key, or Apple's model on this iPhone for free.") {
                            Task {
                                problem = await BrainSwitch.to(.phone)
                                if problem == nil { step = .phone }
                            }
                        }
                        .disabled(!PhoneBrain.possible)
                        if !PhoneBrain.possible { Text("This needs iOS 26 or later.").font(.footnote).foregroundStyle(Theme.dim) }
                        choice("desktopcomputer", "My own relay", "A program you run on your own computer. It also writes up each day and tells voices apart. The evening summary and the backup on this phone are only for Lens without a relay.") {
                            Task {
                                problem = await BrainSwitch.to(.relay)
                                if problem == nil { step = .relay }
                            }
                        }
                        if let problem { Text(problem).font(.callout) }
                    }
                    Section {
                        Button("Not now") { dismiss() }
                    } footer: {
                        Text("The glasses still connect over Bluetooth. You can choose later in Settings.")
                    }
                }
                .onBackdrop()
                .navigationTitle("Welcome to Lens")
                .navigationBarTitleDisplayMode(.inline)
            }
        case .relay:
            RelayPromptView(back: { step = .choice })
        case .phone:
            NavigationStack {
                PhoneSetupView()
                    .toolbar {
                        ToolbarItem(placement: .topBarLeading) { Button("Back") { step = .choice } }
                        ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                    }
            }
        }
    }

    private func choice(_ symbol: String, _ title: String, _ detail: String, _ act: @escaping () -> Void) -> some View {
        Button(action: act) { RowLabel(symbol: symbol, title: title, detail: detail) }.buttonStyle(.plain)
    }
}

/// Settings: which of the two is used, what each can do, and changing it.
struct BrainModeView: View {
    @AppStorage(BrainMode.key) private var stored = ""
    @AppStorage(RelayAddress.key) private var relayAddress = ""
    @State private var asking: BrainMode?
    @State private var problem: String?
    @State private var working = false

    private var mode: BrainMode { stored == BrainMode.phone.rawValue ? .phone : .relay }

    var body: some View {
        Form {
            Section {
                row(.relay, "desktopcomputer", "My own relay", relayAddress.isEmpty ? "A program on your own computer. It has no address yet." : "The program on your own computer.")
                row(.phone, "iphone", "On this phone", PhoneBrain.possible ? "With your own AI key, or Apple's model for free." : "This needs iOS 26 or later.")
                    .disabled(!PhoneBrain.possible)
                if working { ProgressView() }
                if let problem { Text(problem).font(.callout) }
            } footer: {
                Text("Nothing is lost when you change this. Your relay keeps what it has and Lens keeps its address, and your AI key and its settings stay on this phone.")
            }
            if mode == .phone {
                Section { NavigationLink("Set up this phone") { PhoneSetupView() } }
            }
            PhoneMeetingsLeft()
            Section("On this phone") {
                can("Questions after the wake phrase, or a phrase of your own, with an answer on the glasses")
                can("Questions you type or ask from the glasses, with a look at the web where your AI provider has one")
                can("Timers, and things to do into Apple Reminders")
                can("Translation from the languages you pick, or from any whose speech you got from Apple, and how to say it back")
                can("The dashboard with the weather, your calendar and Reminders")
                can("Memory: searching the text kept on this phone, and asking what was said, with the lines it was said in")
                can("A morning briefing, an evening summary, nudges and a card before a meeting, if you switch them on")
                can("Cards that come up by themselves, if you switch them on")
                can("Meetings: recorded through the glasses, and written up when they are over")
            }
            Section("Only with your own relay") {
                cannot("The write-up of each day, week and month")
                cannot("Notes on the glasses while a meeting is going on")
                cannot("Telling voices apart by name")
                cannot("The agents on your computer")
                cannot("A copy of everything in the storage of the glasses")
            }
        }
        .onBackdrop()
        .navigationTitle("What thinks for Lens")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog(asking == .phone ? "Work on this phone alone?" : "Work with your own relay?",
                            isPresented: Binding(get: { asking != nil }, set: { if !$0 { asking = nil } }), titleVisibility: .visible, presenting: asking) { wanted in
            Button(wanted == .phone ? "Use this phone" : "Use my relay") { change(to: wanted) }
            Button("Cancel", role: .cancel) {}
        } message: { wanted in
            Text(wanted == .phone
                 ? "From now on the sound of the glasses is turned into text on this iPhone, and your relay is not asked for anything. Where text goes then: \(PhoneBrain.shared.setup.goes.prefix(1).lowercased() + PhoneBrain.shared.setup.goes.dropFirst()) The day is not written up. \(KeptWords.text)"
                 : "From now on the sound of the glasses goes to your own relay, which keeps the text of it and asks the AI provider it is set to.")
        }
    }

    private func row(_ one: BrainMode, _ symbol: String, _ title: String, _ detail: String) -> some View {
        Button { if one != mode { asking = one } } label: {
            HStack {
                RowLabel(symbol: symbol, title: title, detail: detail, leads: false)
                if one == mode { Image(systemName: "checkmark").foregroundStyle(Theme.signal).accessibilityHidden(true) }
            }
        }
        .buttonStyle(.plain)
        .disabled(working)
        .accessibilityAddTraits(one == mode ? .isSelected : [])
    }

    private func change(to wanted: BrainMode) {
        working = true
        Task {
            problem = await BrainSwitch.to(wanted)
            working = false
        }
    }

    private func can(_ words: String) -> some View { point("checkmark.circle", Theme.signal, words) }
    private func cannot(_ words: String) -> some View { point("desktopcomputer", Theme.dim, words) }
    private func point(_ symbol: String, _ colour: Color, _ words: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            Image(systemName: symbol).foregroundStyle(colour).frame(width: 26).accessibilityHidden(true)
            Text(words)
        }
        .accessibilityElement(children: .combine)
    }
}

/// In place of a page that has no meaning without a relay.
struct NeedsRelayView: View {
    let title: String
    let symbol: String
    let words: String

    var body: some View {
        NavigationStack {
            ContentUnavailableView {
                Label("Needs your own relay", systemImage: symbol)
            } description: {
                Text(words)
            } actions: {
                NavigationLink("What works on this phone") { BrainModeView() }
            }
            .background(Backdrop())
            .navigationTitle(title)
        }
    }
}
