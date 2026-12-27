import SwiftUI

/// The things done rarely and with care: installing firmware, and reading the glasses' own log
/// when something did not work.
struct MaintenanceView: View {
    /// What the glasses said of the extra memory trial (`GlassesAudio.Status.memory`).
    static func memoryTrialSays(_ memory: Int) -> String {
        switch memory & 0xFF {
        case 0: return "Not taken up yet."
        case 1: return "Switched on; the glasses have not finished."
        case 2: return "The glasses looked and went no further: it needs something they are not allowed to change yet. Their log says what."
        case 3: return "It works: \(memory >> 8) MB answer and read back whole."
        case 4: return "It was brought up, but a word did not read back. The glasses' log says where."
        case 5: return "An earlier try was cut short by a restart. The glasses do not try again until they have been without power."
        case 6: return "It was already brought up when the glasses started, and is in use."
        default: return "The glasses answered something this Lens does not know (\(memory))."
        }
    }

    @Environment(GlassesLink.self) private var link
    @AppStorage(GlassesEars.smallerKey) private var smallerSound = false
    @AppStorage(GlassesEars.slowClockKey) private var slowClock = false
    @AppStorage(GlassesEars.radioSleepKey) private var radioSleep = false
    @AppStorage(GlassesEars.deeperRestKey) private var deeperRest = false
    @AppStorage(GlassesEars.deepSleepKey) private var deepSleep = false
    @AppStorage(GlassesEars.deepClockKey) private var deepClock = false
    @AppStorage(GlassesEars.extraMemoryKey) private var extraMemory = false
    @State private var firmware: FirmwareStatus?
    @State private var dashboard: AppUpdateInfo?
    @State private var problem: String?
    @State private var checking = false
    @State private var installing = false
    @State private var appBusy = false
    @State private var confirmInstall = false
    @State private var confirmDashboard = false
    @State private var readingLog = false
    @State private var log: GlassesLog?
    @State private var offer: Relay.OrangeUpdate?
    @State private var update = Update.unknown
    @State private var backup = BackupRun.shared
    @State private var storageBusy = false
    @State private var storageNote: String?
    @State private var confirmForget = false
    @State private var keepsSound = false
    @State private var confirmKeep = false
    @State private var confirmStopKeeping = false
    @State private var confirmBluetoothFlash = false
    @State private var micTest = MicTest.shared
    @State private var ears = GlassesEars.shared
    @State private var linkSpeed = LinkSpeedTest.shared

    /// Where an update from this phone has got to.
    enum Update: Equatable {
        case unknown, checking, current, ready
        case sending(Double)
        case restarting
        case done
        case failed(String)
    }

    struct GlassesLog: Identifiable {
        let id = UUID()
        let sent: Bool
        let text: String
    }

    var body: some View {
        Form {
            if let problem {
                Section { ProblemBanner(text: problem) }
            }

            Section {
                if link.connected, let version = link.firmware {
                    LabeledContent("On the glasses", value: version)
                }
                if let offer {
                    LabeledContent("On your desktop", value: offer.version)
                }
                switch update {
                case .unknown, .checking:
                    HStack { ProgressView(); Text("Checking your desktop") }
                case .current:
                    Label("The glasses are up to date", systemImage: "checkmark.circle.fill").foregroundStyle(Theme.signal)
                case .ready:
                    Button {
                        send()
                    } label: {
                        Label("Update the glasses", systemImage: "arrow.down.circle.fill").font(.headline)
                    }
                    .disabled(!link.connected)
                case .sending(let part):
                    ProgressView(value: part) { Text("Sending, \(Int(part * 100))%") }
                case .restarting:
                    HStack { ProgressView(); Text("The glasses are writing it and will restart") }
                case .done:
                    Label("Updated", systemImage: "checkmark.circle.fill").foregroundStyle(Theme.signal)
                case .failed(let why):
                    ProblemBanner(text: why) { Task { await check() } }
                }
            } header: {
                Text("Firmware")
            } footer: {
                switch update {
                case .ready where !link.connected:
                    Text("Connect the glasses to update them.")
                case .ready, .sending:
                    Text("Takes a minute or two. Keep Lens open and the glasses nearby. The glasses check every byte before writing anything, and the stock firmware beside it is not touched.")
                case .restarting:
                    Text("The display goes dark for up to a minute. Lens finds the glasses again by itself.")
                default:
                    Text("The build on your desktop is sent straight to the glasses. No Roll Back is needed.")
                }
            }

            Section {
                NavigationLink {
                    FirmwareUpdateView()
                } label: {
                    Label("Install from the stock firmware", systemImage: "arrow.uturn.backward.circle")
                }
            } footer: {
                Text("Only for a first install, or after a Roll Back: sends the whole package to glasses that are on the stock firmware.")
            }

            Section {
                Button {
                    readLog()
                } label: {
                    if readingLog {
                        HStack { ProgressView(); Text("Reading the log") }
                    } else {
                        Label("Read the glasses' log", systemImage: "doc.text.magnifyingglass")
                    }
                }
                .disabled(readingLog || !link.connected)
            } footer: {
                Text(link.connected
                    ? "The last few minutes of what the glasses wrote down, for finding out why something did not work. A copy goes to your desktop."
                    : "Connect the glasses to read their log.")
            }

            Section {
                switch backup.state {
                case .running(let progress):
                    ProgressView(value: progress.fraction) {
                        Text(progress.waiting ? "Waiting for the glasses and your desktop" : progress.line)
                    } currentValueLabel: {
                        Text(["\(Int(progress.fraction * 100))%", BackupRun.remaining(progress.eta)].compactMap { $0 }.joined(separator: ", "))
                    }
                    Button("Stop", role: .cancel) { backup.stop() }
                case .idle, .done, .failed:
                    Button {
                        backup.start(link: link)
                    } label: {
                        Label("Back up the glasses", systemImage: "externaldrive.badge.checkmark")
                    }
                    .disabled(!link.connected)
                    if case .done(let complete, _) = backup.state {
                        Label(complete ? "Backed up and checked" : "Finished, with gaps",
                              systemImage: complete ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(complete ? Theme.signal : .orange)
                    }
                    if case .failed(let why) = backup.state {
                        ProblemBanner(text: why)
                    }
                }
            } footer: {
                switch backup.state {
                case .running:
                    Text("Keep Lens open and the glasses nearby. If the link drops or you stop, what was copied is kept on your desktop and it carries on from there.")
                case .done(let complete, _):
                    Text(complete
                        ? "The copy is on your desktop, in glasses-relay/backup. It holds the glasses' pairing keys, so it stays there."
                        : "Something could not be read. On your desktop, run relay/tools/verify-backup.mjs to see what.")
                default:
                    Text(link.connected
                        ? "Copies what only these glasses have to your desktop (their Bluetooth address, calibration and keys in the first couple of minutes, then the boot code and the font) and checks the rest. It only reads: nothing on the glasses is changed. Half an hour to an hour in all; you can keep using the glasses."
                        : "Connect the glasses to back them up.")
                }
            }

            Section {
                Toggle("Listen only through the glasses", isOn: Binding(get: { ears.allowed }, set: { ears.allowed = $0 }))
                LabeledContent("Listening through") {
                    Text(ears.line).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.trailing)
                }
                Button {
                    micTest.start(link: link)
                } label: {
                    switch micTest.state {
                    case .asking:
                        HStack { ProgressView(); Text("Asking the glasses to record") }
                    case .recording:
                        HStack { ProgressView(); Text("Recording: talk now").font(.headline) }
                    case .fetching(let clip, let of, let part):
                        ProgressView(value: part) { Text((of > 1 ? "Fetching clip \(clip + 1) of \(of)" : "Fetching the clip") + ", \(Int(part * 100))%") }
                    case .sending(let clip, let of):
                        HStack { ProgressView(); Text(of > 1 ? "Your desktop is listening to clip \(clip + 1) of \(of)" : "Your desktop is listening to it") }
                    case .idle, .done, .failed, .pairs:
                        Label("Send a microphone test", systemImage: "waveform.badge.mic")
                    }
                }
                .disabled(micTest.running || !link.connected)
                Button {
                    micTest.startPairs(link: link)
                } label: {
                    if case .pairs(let say, let pass, let of, let fetched) = micTest.state {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(say).font(.headline)
                            if let fetched {
                                ProgressView(value: fetched) { Text("Pass \(pass + 1) of \(of): fetching, \(Int(fetched * 100))%") }
                            } else {
                                HStack { ProgressView(); Text("Pass \(pass + 1) of \(of)") }
                            }
                        }
                    } else {
                        Label("Test the other microphones", systemImage: "mic.badge.plus")
                    }
                }
                .disabled(micTest.running || !link.connected)
                if case .done(let outcomes) = micTest.state {
                    ForEach(outcomes) { outcome in
                        if outcome.ok {
                            Label(outcome.text, systemImage: "checkmark.circle.fill").foregroundStyle(Theme.signal)
                        } else {
                            ProblemBanner(text: outcome.text)
                        }
                    }
                }
                if case .failed(let why) = micTest.state {
                    ProblemBanner(text: why)
                }
                Button {
                    ears.sendMinute()
                } label: {
                    switch ears.minute {
                    case .collecting(let seconds):
                        HStack { ProgressView(); Text("Keeping what the glasses hear, \(seconds) s so far") }
                    case .sending:
                        HStack { ProgressView(); Text("Your desktop is listening to it") }
                    case .idle, .done, .failed:
                        Label("Send a minute of what the glasses hear", systemImage: "waveform")
                    }
                }
                .disabled(!link.connected || !ears.allowed || ears.minute == .sending || { if case .collecting = ears.minute { true } else { false } }())
                if case .done(let what) = ears.minute {
                    Label(what, systemImage: "checkmark.circle.fill").foregroundStyle(Theme.signal)
                }
                if case .failed(let why) = ears.minute {
                    ProblemBanner(text: why)
                }
                Toggle("Smaller sound from the glasses (uses more battery)", isOn: $smallerSound)
                if smallerSound {
                    Toggle("Finer sound (32 kbit/s)", isOn: Binding(
                        get: { UserDefaults.standard.integer(forKey: GlassesEars.kbpsKey) == 32 },
                        set: { UserDefaults.standard.set($0 ? 32 : 24, forKey: GlassesEars.kbpsKey) }
                    ))
                }
            } footer: {
                Text(link.connected
                    ? "The glasses record a few seconds from their own microphone and say when to talk. The clip goes to your desktop, which keeps it in glasses-relay/mic-tests and says whether it could make out speech. A minute of what they hear while listening goes to the same place, and is sent by itself when listening through the glasses is switched on. The sound goes nowhere else. The glasses send speech in a simple form that costs them little. Smaller sound (Opus) is a third as much to send and to keep on the glasses, and many times the work for them while someone speaks; it is taken up within ten seconds."
                    : "Connect the glasses to send a microphone test.")
            }

            Section {
                Toggle("Slower processor while the display is off", isOn: $slowClock)
                Text("What can go wrong: listening may stutter or lose a little sound. The glasses notice and go back to full speed by themselves.")
                    .font(.footnote).foregroundStyle(Theme.dim)
                Toggle("Radio asleep between its events", isOn: $radioSleep)
                Text("What can go wrong: the link to the phone may drop and not come back until the glasses are restarted. What they hear meanwhile is kept on the glasses.")
                    .font(.footnote).foregroundStyle(Theme.dim)
                Toggle("Deeper rest while folded", isOn: $deeperRest)
                Text("Folded for twenty seconds, the radio sleeps between its events, the processor goes at half pace and the phone is asked to wait up to a second and a half for the glasses. What can go wrong: the link may drop while they are folded; opening them puts everything back.")
                    .font(.footnote).foregroundStyle(Theme.dim)
                Toggle("Deep sleep after \(GlassesEars.deepSleepMinutes) minutes folded", isOn: $deepSleep)
                Text("The glasses end the link and stop advertising, as the maker's firmware does, until they are opened or put on a charger; Lens finds them again a few seconds after. Nothing reaches them meanwhile.")
                    .font(.footnote).foregroundStyle(Theme.dim)
                if deepSleep {
                    Toggle("Stop the processor's clock as well", isOn: $deepClock)
                    Text("Untried on these glasses. What can go wrong: they may restart by themselves while folded (the log then says so and these trials go off), opening them may take up to eight seconds to be noticed, and a fault would start the maker's firmware until Orange is installed again.")
                        .font(.footnote).foregroundStyle(Theme.dim)
                }
                if let power = ears.status?.power {
                    if slowClock {
                        Text(power & 4 != 0 ? "The glasses went back to full pace: half was too slow for what they were doing."
                            : power & 2 != 0 ? "At half pace now." : power & 1 != 0 ? "Allowed; at full pace now." : "Not taken up yet.")
                            .font(.footnote).foregroundStyle(Theme.dim)
                    }
                    if radioSleep {
                        Text(power & 16 != 0 ? "The glasses keep the radio awake again: the link went wrong with it asleep."
                            : power & 8 != 0 ? "The radio may sleep." : "Not taken up yet.")
                            .font(.footnote).foregroundStyle(Theme.dim)
                    }
                    if deeperRest || deepSleep {
                        Text(power & 256 != 0 ? "The glasses restarted while one of the folded trials was acting. Send their log from here."
                            : (power & 96 != 0 ? "The folded trials are allowed." : "The folded trials are not taken up yet.")
                                + (power & 512 != 0 ? " The glasses gave up stopping the clock." : ""))
                            .font(.footnote).foregroundStyle(Theme.dim)
                    }
                } else if (slowClock || radioSleep || deeperRest || deepSleep) && link.connected {
                    Text("These glasses' firmware does not have the trials, or has not answered yet.")
                        .font(.footnote).foregroundStyle(Theme.dim)
                }
                if let note = ears.trialNote {
                    ProblemBanner(text: note)
                }
            } header: {
                Text("Battery trials")
            } footer: {
                Text("All are off whenever the glasses start, and are taken up within ten seconds while listening through the glasses is on. They change nothing you can see; the glasses' log says once a minute what the batteries give, and after each folded rest what they gave on average. If the glasses restart, Lens switches all of them off here.")
            }

            Section {
                Toggle("Try the extra memory", isOn: $extraMemory)
                Text("What can go wrong: the glasses may restart, once, and may then start their original software instead of Orange. They do not try again after that.")
                    .font(.footnote).foregroundStyle(Theme.dim)
                if extraMemory {
                    if let memory = ears.status?.memory {
                        Text(Self.memoryTrialSays(memory))
                            .font(.footnote).foregroundStyle(Theme.dim)
                    } else if link.connected {
                        Text("These glasses' firmware does not have this trial, or has not answered yet.")
                            .font(.footnote).foregroundStyle(Theme.dim)
                    }
                }
            } header: {
                Text("Extra memory")
            } footer: {
                Text("The glasses have 64 MB of memory that their own software does not use yet. Switched on, they try once to bring it up, a minute or more after they start, and test all of it; nothing is kept in it. It is taken up within ten seconds while listening through the glasses is on. The glasses' log says what was found. Off whenever the glasses start.")
            }

            Section {
                Button {
                    ears.askShipTest()
                } label: {
                    Label("Test ship mode (on the charger)", systemImage: "powersleep")
                }
                .disabled(!link.connected)
                if let power = ears.status?.power, power & 7168 != 0 {
                    Text(power & 1024 != 0 ? "Refused: the glasses are not on a charger. Nothing was written."
                        : power & 2048 != 0 ? "Both batteries were asked. Take the glasses off the charger: if they go off, ship mode works; put them back on it to start them. If they are still running a minute later the glasses take the setting back out."
                        : "Over: the glasses kept running, so the setting was taken back out. Their log says what each battery answered.")
                        .font(.footnote).foregroundStyle(Theme.dim)
                }
            } header: {
                Text("Ship mode")
            } footer: {
                Text("Ship mode is each battery cutting itself off, for when the glasses are empty, so that it is not drained further; only a charger brings them back, and they then start as from cold. It is not switched on for an empty battery yet. This tries it once with the charger connected, where it cannot leave the glasses dead, and is taken up within ten seconds while listening through the glasses is on.")
            }

            Section {
                Button {
                    linkSpeed.start(link: link)
                } label: {
                    if case .running(let stage) = linkSpeed.state {
                        HStack { ProgressView(); Text("Measuring: \(stage.lowercased())") }
                    } else {
                        Label("Test the link speed", systemImage: "speedometer")
                    }
                }
                .disabled(linkSpeed.running || !link.connected)
                if case .done(let result) = linkSpeed.state {
                    LabeledContent("Glasses to phone", value: GlassesLinkSpeed.Result.rate(result.down))
                    LabeledContent("Phone to glasses", value: GlassesLinkSpeed.Result.rate(result.up))
                    Text(result.facts.short + (result.wrong > 0 ? ". \(result.wrong) bytes arrived wrong." : ""))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                if case .failed(let why) = linkSpeed.state {
                    ProblemBanner(text: why)
                }
            } footer: {
                Text(link.connected
                    ? "Sends made-up bytes each way over Bluetooth for a few seconds and says how fast they went. The figures, and what the link was running at, go to your desktop's log."
                    : "Connect the glasses to test the link.")
            }

            Section {
                Button {
                    testStorage(again: storageNote?.contains("restarted") == true)
                } label: {
                    if storageBusy {
                        HStack { ProgressView(); Text("Working on the glasses' storage") }
                    } else {
                        Label("Test the glasses' storage", systemImage: "memorychip")
                    }
                }
                .disabled(storageBusy || !link.connected)
                Toggle(isOn: Binding(
                    get: { keepsSound },
                    set: { on in if on { confirmKeep = true } else { confirmStopKeeping = true } }
                )) {
                    Label("Keep hours of audio on the glasses", systemImage: "waveform.badge.plus")
                }
                .disabled(storageBusy || !link.connected)
                Button(role: .destructive) {
                    confirmForget = true
                } label: {
                    Label("Forget what the glasses are holding", systemImage: "trash")
                }
                .disabled(storageBusy || !link.connected)
                Button(role: .destructive) {
                    confirmBluetoothFlash = true
                } label: {
                    Label("Look at the Bluetooth chip's storage", systemImage: "exclamationmark.triangle")
                }
                .disabled(storageBusy || !link.connected)
                if let storageNote {
                    Text(storageNote).font(.footnote).foregroundStyle(.secondary)
                }
            } footer: {
                Text("Sound heard while the phone is away is kept on the glasses' own storage, in the space the stock firmware used for its recordings. The test erases, writes and reads back one unused block, and has to pass once before anything is kept. Back up the glasses first.")
            }
            .confirmationDialog("Erase the sound the glasses are holding? What the phone has not fetched is lost.", isPresented: $confirmForget, titleVisibility: .visible) {
                Button("Forget it", role: .destructive) { forgetStored() }
            }
            .confirmationDialog("Keep hours of audio on the glasses? This cannot be undone. The stock firmware's saved data on the glasses (its own pairing, settings and recordings) will be erased, and the stock firmware will set itself up fresh if it ever runs again. The storage test runs first if it has not passed.", isPresented: $confirmKeep, titleVisibility: .visible) {
                Button("Erase stock's data and keep audio", role: .destructive) { keepSound(true) }
            }
            .confirmationDialog("Stop keeping audio on the glasses? What they hold and the phone has not fetched is erased. Away from the phone they will then hold only a few minutes. The stock firmware's data does not come back.", isPresented: $confirmStopKeeping, titleVisibility: .visible) {
                Button("Stop and erase", role: .destructive) { keepSound(false) }
            }
            .confirmationDialog("Look at the Bluetooth chip's own storage? Orange has never read it. If it does not answer, the glasses restart into the stock firmware and Orange has to be installed again. A backup does not need this.", isPresented: $confirmBluetoothFlash, titleVisibility: .visible) {
                Button("Look anyway", role: .destructive) { lookAtBluetoothFlash() }
            }
            .task(id: link.connected) {
                guard link.connected else { return }
                if let keeps = try? await link.keepsSound() { keepsSound = keeps }
            }

            if !link.enabled {
                // Only the desktop can do these, and only while this phone leaves the glasses to it.
                Section {
                    LabeledContent("Connection") {
                        Text(firmware?.connected == true ? "Glasses connected" : (firmware?.checkedAt == nil ? "Not checked" : "Not connected"))
                            .foregroundStyle(.secondary)
                    }
                    if let version = firmware?.currentVersion {
                        LabeledContent("Firmware", value: version)
                    }
                    if let battery = firmware?.batteryLevel {
                        LabeledContent("Battery", value: "\(battery)%")
                    }
                    if let checkedAt = firmware?.checkedAt {
                        LabeledContent("Last checked") {
                            Text(Date(timeIntervalSince1970: Double(checkedAt) / 1000), style: .relative)
                        }
                    }
                    if let detail = firmware?.detail {
                        Text(detail)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    Button {
                        Task { await checkFirmware() }
                    } label: {
                        if checking { ProgressView() } else { Label("Check glasses firmware", systemImage: "arrow.triangle.2.circlepath") }
                    }
                    .disabled(checking || installing)
                    Button(role: .destructive) {
                        confirmInstall = true
                    } label: {
                        if installing { ProgressView() } else { Label("Install firmware", systemImage: "arrow.down.circle") }
                    }
                    .disabled(firmware?.canInstall != true || checking || installing)
                } header: {
                    Text("Glasses firmware")
                } footer: {
                    Text("Checking changes nothing. Install becomes available once the battery, free space and package checks all pass.")
                }

                Section {
                    LabeledContent("Dashboard app", value: dashboard?.currentVersion ?? "Not installed")
                    if let candidate = dashboard?.candidateVersion {
                        LabeledContent("Packaged update", value: candidate)
                    }
                    if let detail = dashboard?.detail {
                        Text(detail)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    Button {
                        Task { await checkDashboard() }
                    } label: {
                        if appBusy { ProgressView() } else { Label("Check dashboard app", systemImage: "arrow.triangle.2.circlepath") }
                    }
                    .disabled(appBusy || checking || installing)
                    Button(role: .destructive) {
                        confirmDashboard = true
                    } label: {
                        if appBusy { ProgressView() } else { Label("Update dashboard app", systemImage: "arrow.down.circle") }
                    }
                    .disabled(dashboard?.canInstall != true || appBusy || checking || installing)
                } header: {
                    Text("Dashboard app")
                } footer: {
                    Text("Miniapp updates use the app runtime, not firmware OTA. Every transfer is hash-verified and confirmed by version readback.")
                }

            }
        }
        .onBackdrop()
        .navigationTitle("Maintenance")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .task { await check() }
        .onChange(of: link.firmware) { _, _ in settle() }
        .sheet(item: $log) { log in
            NavigationStack {
                ScrollView {
                    Text(log.text)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding()
                }
                .navigationTitle(log.sent ? "Log, sent to the desktop" : "Log, not sent")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) { ShareLink(item: log.text) }
                    ToolbarItem(placement: .topBarTrailing) { Button("Done") { self.log = nil } }
                }
            }
        }
        .alert("Install firmware?", isPresented: $confirmInstall) {
            Button("Cancel", role: .cancel) {}
            Button("Install", role: .destructive) { Task { await installFirmware() } }
        } message: {
            Text("Keep the glasses nearby and awake, and leave Lens open until it finishes.")
        }
        .alert("Update dashboard app?", isPresented: $confirmDashboard) {
            Button("Cancel", role: .cancel) {}
            Button("Update", role: .destructive) { Task { await installDashboard() } }
        } message: {
            Text("Keep the glasses nearby and awake until it finishes.")
        }
    }

    /// Ask the desktop what it has, and compare it with what the glasses say they run.
    private func check() async {
        update = .checking
        do {
            guard let relay = Relay.current else { throw RelayError.badURL }
            offer = try await relay.orangeUpdate()
            settle()
        } catch {
            offer = nil
            update = .failed(message(error))
        }
    }

    /// Up to date or not, once both sides are known. An update under way is left alone until
    /// the glasses come back calling themselves by the new name.
    private func settle() {
        guard let offer else { return }
        let same = link.firmware == offer.version
        switch update {
        case .sending: return
        case .restarting: if same { update = .done }
        case .done: return
        default: update = same ? .current : .ready
        }
    }

    private func send() {
        guard let offer else { return }
        update = .sending(0)
        UIApplication.shared.isIdleTimerDisabled = true
        Task {
            defer { UIApplication.shared.isIdleTimerDisabled = false }
            do {
                try await link.install(offer) { part in
                    Task { @MainActor in
                        if case .sending = update { update = .sending(part) }
                    }
                }
                update = .restarting
                // If they have not come back as the new build in three minutes, say so.
                try? await Task.sleep(for: .seconds(180))
                if update == .restarting {
                    update = .failed("The glasses have not come back on the new build. If they show the stock firmware, the update was not written whole and they fell back safely: install from the stock firmware below.")
                }
            } catch {
                update = .failed(message(error))
            }
        }
    }

    private func testStorage(again: Bool) {
        storageBusy = true
        storageNote = nil
        Task {
            defer { storageBusy = false }
            do {
                let result = try await link.testStorage(again: again)
                if result.passed {
                    let times = [result.eraseMicros.map { "erase \($0 / 1000) ms" }, result.programMicros.map { "page write \($0 / 1000) ms" }].compactMap { $0 }
                    storageNote = "Passed on block \(result.block)" + (times.isEmpty ? "." : " (" + times.joined(separator: ", ") + ").")
                } else if result.why?.contains("restarted") == true {
                    storageNote = "The glasses restarted during the last test (block \(result.block)). Read their log before trying again; tapping the test again runs it regardless."
                } else {
                    storageNote = "Not passed: \(result.why ?? "no reason given"). Nothing will be kept on the glasses."
                }
            } catch {
                storageNote = error.localizedDescription
            }
        }
    }

    private func keepSound(_ on: Bool) {
        storageBusy = true
        storageNote = nil
        Task {
            defer { storageBusy = false }
            do {
                try await link.keepSound(on)
                keepsSound = on
                storageNote = on
                    ? "The glasses now keep what they hear on their own storage while the phone is away."
                    : "The glasses keep nothing on their storage now."
            } catch {
                storageNote = error.localizedDescription
                if let keeps = try? await link.keepsSound() { keepsSound = keeps }
            }
        }
    }

    private func lookAtBluetoothFlash() {
        storageBusy = true
        storageNote = nil
        Task {
            defer { storageBusy = false }
            do {
                if let words = try await link.lookAtBluetoothFlash() {
                    let read = words.compactMap { $0 }
                    storageNote = "The Bluetooth chip's storage answered \(read.count) of \(words.count) reads"
                        + (read.isEmpty ? "." : ": " + read.map { String(format: "%08x", $0) }.joined(separator: " ") + ".")
                    LinkJournal.note(storageNote ?? "")
                } else {
                    storageNote = "An earlier look was cut short by a restart, so the glasses will not look again until they have been switched off and on."
                }
            } catch {
                storageNote = error.localizedDescription
            }
        }
    }

    private func forgetStored() {
        storageBusy = true
        storageNote = nil
        Task {
            defer { storageBusy = false }
            do {
                try await link.forgetStoredSound()
                storageNote = "The glasses hold no sound now."
            } catch {
                storageNote = error.localizedDescription
            }
        }
    }

    private func readLog() {
        readingLog = true
        Task {
            defer { readingLog = false }
            do {
                let read = try await link.sendLog()
                log = GlassesLog(sent: read.sent, text: read.bluetooth.isEmpty ? "The log has no Bluetooth lines." : read.bluetooth)
            } catch {
                problem = error.localizedDescription
            }
        }
    }

    private func load() async {
        guard !link.enabled, let relay = Relay.current else { return }
        firmware = try? await relay.firmwareStatus()
        dashboard = try? await relay.dashboardStatus()
    }

    private func checkFirmware() async {
        checking = true
        defer { checking = false }
        problem = nil
        do {
            guard let relay = Relay.current else { throw RelayError.badURL }
            firmware = try await relay.checkFirmware()
        } catch {
            problem = message(error)
            firmware = try? await Relay.current?.firmwareStatus()
        }
    }

    private func installFirmware() async {
        installing = true
        defer { installing = false }
        problem = nil
        do {
            guard let relay = Relay.current else { throw RelayError.badURL }
            firmware = try await relay.installFirmware()
        } catch {
            problem = message(error)
            firmware = try? await Relay.current?.firmwareStatus()
        }
    }

    private func checkDashboard() async {
        appBusy = true
        defer { appBusy = false }
        problem = nil
        do {
            guard let relay = Relay.current else { throw RelayError.badURL }
            dashboard = try await relay.checkDashboard()
        } catch {
            problem = message(error)
            dashboard = try? await Relay.current?.dashboardStatus()
        }
    }

    private func installDashboard() async {
        appBusy = true
        defer { appBusy = false }
        problem = nil
        do {
            guard let relay = Relay.current else { throw RelayError.badURL }
            dashboard = try await relay.installDashboard()
        } catch {
            problem = message(error)
            dashboard = try? await Relay.current?.dashboardStatus()
        }
    }

    private func message(_ error: Error) -> String {
        (error as? RelayError)?.localizedDescription ?? error.localizedDescription
    }
}
