import SwiftUI

/// The things done rarely and with care: installing firmware, and reading the glasses' own log
/// when something did not work.
struct MaintenanceView: View {
    @Environment(GlassesLink.self) private var link
    @AppStorage(GlassesEars.slowClockKey) private var slowClock = false
    @AppStorage(GlassesEars.radioSleepKey) private var radioSleep = false
    @AppStorage(GlassesEars.deeperRestKey) private var deeperRest = false
    @AppStorage(GlassesEars.deepSleepKey) private var deepSleep = false
    @AppStorage(GlassesEars.deepClockKey) private var deepClock = false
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
    @State private var offer: Relay.IoLocalUpdate?
    @State private var update = Update.unknown
    @State private var backup = BackupRun.shared
    @State private var storageBusy = false
    @State private var storageNote: String?
    @State private var confirmForget = false
    @State private var keepsSound = false
    @State private var confirmStopKeeping = false
    @State private var ears = GlassesEars.shared
    @State private var boneMic = BoneMic.idle
    @State private var boneCompare = BoneCompare.idle
    @State private var radio: RadioCheck.State?
    @State private var radioNote: String?
    @State private var radioBusy = false
    @State private var valuesNote: String?
    @State private var confirmRadioRestart = false
    @State private var memory: ExtraMemory.State?
    @State private var memoryOff = ExtraMemory.OffTime.halfMinute
    @State private var memoryNote: String?
    @State private var memoryBusy = false
    @State private var compass = CompassKeeper.shared
    @State private var confirmCompass = false
    @State private var settingUpCompass = false

    /// Where the bone-conduction microphone's test has got to.
    enum BoneCompare: Equatable {
        case idle
        case running(BoneMicCompare.State?)
        case done(BoneMicCompare.State)
        case failed(String)

        var busy: Bool {
            if case .running = self { return true }
            return false
        }
    }

    enum BoneMic: Equatable {
        case idle
        case running(BoneMicTest.State?)
        case done(BoneMicTest.State)
        case failed(String)
    }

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
                LabeledContent("Listening through") {
                    Text(ears.line).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.trailing)
                }
            } footer: {
                Text("Lens listens only through the glasses' own microphone, never the phone's. The glasses send speech in a simple form that costs them little.")
            }

            Section {
                Text(compass.statusWords)
                if compass.setUp {
                    Text(compass.walkWords).font(.footnote).foregroundStyle(Theme.dim)
                    if !compass.walk.done {
                        Button {
                            compass.checkingUntil == nil ? compass.checkWhileWalking() : compass.stopChecking()
                        } label: {
                            Label(compass.checkingUntil == nil ? "Check while I walk, for 15 minutes" : "Stop checking",
                                  systemImage: "figure.walk")
                        }
                        .disabled(!link.connected)
                    }
                }
                if let problem = compass.problem {
                    Text(problem).font(.footnote).foregroundStyle(.orange)
                }
                Button(role: .destructive) {
                    confirmCompass = true
                } label: {
                    Label(compass.setUp ? "Set up again" : "Set up", systemImage: "location.north.line")
                }
                .disabled(!link.connected)
                .confirmationDialog(
                    compass.setUp ? "Set up the compass again?" : "Set up the compass?", isPresented: $confirmCompass, titleVisibility: .visible
                ) {
                    Button(compass.setUp ? "Forget it and set up again" : "Set up", role: compass.setUp ? .destructive : nil) {
                        Task {
                            if compass.setUp { try? await compass.forget() }
                            settingUpCompass = true
                        }
                    }
                } message: {
                    Text(compass.setUp
                        ? "The glasses and Lens forget which way your head faces, the walks checked so far and the correction. The set-up takes about two minutes, with the phone's Compass app beside you."
                        : "About two minutes, with the phone's Compass app beside you.")
                }
            } header: {
                Text("Compass")
            } footer: {
                Text("The glasses save their compass set-up and keep it through a restart; Lens holds a copy and gives it back if they lose it. Lens tells them how far magnetic north is from true north here, and while you walk a route it checks their heading against the way you are going: sums of angles only, never where you are.")
            }
            .task(id: link.connected) { await compass.sync() }

            Section {
                switch boneMic {
                case .running(let state):
                    let measured = state?.phase == .listening ? Double(state?.measuredMillis ?? 0) / 10_000 : (state?.phase == .restoring ? 1 : 0)
                    ProgressView(value: measured) {
                        Text(state.map(BoneMicTest.instruction) ?? "Asking the glasses")
                            .font(.headline)
                    }
                default:
                    Button {
                        testBoneMic()
                    } label: {
                        Label("Test the bone-conduction microphone (10 s)", systemImage: "waveform.and.person.filled")
                    }
                    .disabled(!link.connected || boneCompare.busy)
                }
                if case .done(let state) = boneMic {
                    ForEach(BoneMicTest.summary(state.rows), id: \.self) { line in
                        Text(line).font(.footnote)
                    }
                    ForEach(Array(state.rows.enumerated()), id: \.offset) { at, row in
                        Text(String(format: "%@  level %.1f dB, peak %.1f dB, %d crossings, %d of %d own%@",
                                    at == 0 ? "Usual" : "Second \(at)", row.level, row.peak, row.crossings, row.own, row.frames,
                                    row.overruns > 0 || row.lost > 0 ? ", \(row.lost) lost" : ""))
                            .font(.caption.monospaced()).foregroundStyle(Theme.dim)
                    }
                }
                if case .failed(let why) = boneMic {
                    ProblemBanner(text: why)
                }
                switch boneCompare {
                case .running(let state):
                    let measured = state?.phase == .listening ? Double(state?.measuredMillis ?? 0) / 10_000 : (state?.phase == .restoring ? 1 : 0)
                    ProgressView(value: measured) {
                        Text(BoneMicCompare.instruction(state))
                            .font(.headline)
                    }
                default:
                    Button {
                        compareBoneMic()
                    } label: {
                        Label("Compare the bone-conduction and left microphones (10 s)", systemImage: "waveform.badge.magnifyingglass")
                    }
                    .disabled(!link.connected || { if case .running = boneMic { return true } else { return false } }())
                }
                if case .done(let state) = boneCompare {
                    ForEach(BoneMicCompare.summary(state), id: \.self) { line in
                        Text(line).font(.footnote)
                    }
                    Text("Each second: L the left microphone and B the bone-conduction one in dB, B-L how far apart, band how much of B is voice-like, alike how closely the two rise and fall together, then frames of 50 each rule marked as your own voice.")
                        .font(.caption).foregroundStyle(Theme.dim)
                    ForEach(Array(state.seconds.enumerated()), id: \.offset) { at, second in
                        Text(BoneMicCompare.line(at, second))
                            .font(.caption2.monospaced()).foregroundStyle(Theme.dim)
                    }
                }
                if case .failed(let why) = boneCompare {
                    ProblemBanner(text: why)
                }
            } header: {
                Text("Bone-conduction microphone")
            } footer: {
                Text(link.connected
                    ? "For ten seconds the glasses listen through the microphone in the frame that hears your own voice through your head, and say how loud it was each second. Wear the glasses. Speak normally for the first five seconds, then stay silent while someone else or a TV talks for the last five. Normal listening stops for those seconds and starts again by itself; nothing heard in them is kept or sent. The numbers also go into the glasses' log. The second button listens through that microphone and the left one together, to set them side by side: keep the glasses on and do not touch them, and follow the words on the screen. From the second second on, that test also turns both microphones up by 12 dB, and turns them back when it ends."
                    : "Connect the glasses to test their bone-conduction microphone.")
            }

            Section {
                Toggle("Slower processor while the display is off", isOn: $slowClock)
                Text("What can go wrong: listening may stutter or lose a little sound. The glasses notice and go back to full speed by themselves.")
                    .font(.footnote).foregroundStyle(Theme.dim)
                Toggle("Radio asleep between its events", isOn: $radioSleep)
                Text("Leave this off. It has dropped the link in every test so far, and once the glasses did not come back until they were fully restarted by holding the crown for ten seconds. With it on, the radio may sleep between its events while the glasses are folded. After one failure they keep the radio awake until they restart, and they now try to bring the link back by themselves; that has not been tested on the glasses yet.")
                    .font(.footnote).foregroundStyle(Theme.dim)
                Toggle("Deeper rest while folded", isOn: $deeperRest)
                Text("Folded for twenty seconds, the radio sleeps between its events, the processor goes at half pace and the phone is asked to wait up to a second and a half for the glasses. What can go wrong: the link may drop while they are folded; opening them puts everything back.")
                    .font(.footnote).foregroundStyle(Theme.dim)
                Toggle("Deep sleep after \(GlassesEars.deepSleepMinutes) minutes folded", isOn: $deepSleep)
                Text("The glasses end the link and stop advertising, as the maker's firmware does, until they are opened or put on a charger; Lens finds them again a few seconds after. Nothing reaches them meanwhile.")
                    .font(.footnote).foregroundStyle(Theme.dim)
                if deepSleep {
                    Toggle("Stop the processor's clock as well", isOn: $deepClock)
                    Text("Untried on these glasses. What can go wrong: they may restart by themselves while folded (the log then says so and these trials go off), opening them may take up to eight seconds to be noticed, and a fault would start the maker's firmware until io-local is installed again.")
                        .font(.footnote).foregroundStyle(Theme.dim)
                }
                if let power = ears.status?.power {
                    if slowClock {
                        Text(power & 4 != 0 ? "The glasses went back to full pace: half was too slow for what they were doing."
                            : power & 2 != 0 ? "At half pace now." : power & 1 != 0 ? "Allowed; at full pace now." : "Not taken up yet.")
                            .font(.footnote).foregroundStyle(Theme.dim)
                    }
                    if radioSleep {
                        Text(power & 16 != 0 ? "The link went wrong with the radio asleep. The glasses keep it awake until they restart; switching this off and on does not change that."
                            : power & 8 != 0 ? "The radio may sleep while the glasses are folded." : "Not taken up yet.")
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
                Text("All are off whenever the glasses start, and are taken up within ten seconds while Lens is listening. They change nothing you can see; the glasses' log says once a minute what the batteries give, and after each folded rest what they gave on average. If the glasses restart, Lens switches all of them off here.")
            }

            Section {
                Button {
                    readValues()
                } label: {
                    if radioBusy {
                        HStack { ProgressView(); Text("Asking the glasses") }
                    } else {
                        Label("Read radio and battery values", systemImage: "list.bullet.rectangle")
                    }
                }
                .disabled(radioBusy || !link.connected)
                if let valuesNote {
                    Text(valuesNote).font(.footnote).foregroundStyle(.secondary)
                }
            } footer: {
                Text("The glasses read what their radio and battery chips hold and write it into their log, as lines that begin with [PROBE]. A copy of the log goes to your desktop. It only reads: nothing on the glasses is changed.")
            }

            Section {
                Toggle("Maker's radio timing, next restart only", isOn: radioTrial(.lead))
                Text("How long before each radio event the glasses get ready: 1 ms as the maker's firmware has it, rather than 51. What can go wrong: the link may be slower, drop, or not come back until the glasses are restarted again.")
                    .font(.footnote).foregroundStyle(Theme.dim)
                Toggle("Maker's receive gain, next restart only", isOn: radioTrial(.gain))
                Text("How much the glasses turn their receiver up near the phone, and how they recover when your head is in the way. What can go wrong: the glasses may hear the phone badly, or not at all, until they are restarted again.")
                    .font(.footnote).foregroundStyle(Theme.dim)
                if let radio, let words = RadioCheck.words(radio) {
                    Text(words).font(.footnote).foregroundStyle(Theme.dim)
                }
                if let radio, !radio.next.isEmpty {
                    Button {
                        confirmRadioRestart = true
                    } label: {
                        Label("Restart the glasses now", systemImage: "arrow.clockwise")
                    }
                    .disabled(radioBusy || !link.connected)
                    .confirmationDialog("Restart the glasses? Lens finds them again by itself. Leave them running for more than a minute before restarting them again, or they start their original software.", isPresented: $confirmRadioRestart, titleVisibility: .visible) {
                        Button("Restart") { restartForRadio() }
                    }
                }
                if let radioNote {
                    Text(radioNote).font(.footnote).foregroundStyle(.orange)
                }
            } header: {
                Text("Radio trials")
            } footer: {
                Text("Off as they come. The radio takes these only as it starts, so each is used by the next restart, whatever causes it, and by that one only: the restart after it is back to normal. Try one at a time. The glasses' log says when one is used.")
            }
            .task(id: link.connected) {
                radio = link.connected ? try? await link.radioState() : nil
            }

            Section {
                ForEach(ExtraMemory.Step.allCases, id: \.self) { step in
                    if step == .retain {
                        Picker("Clock off for", selection: $memoryOff) {
                            ForEach(ExtraMemory.OffTime.allCases, id: \.self) { Text($0.title).tag($0) }
                        }
                        .disabled(memoryBusy)
                    }
                    Button(step.title) { memoryStep(step) }
                        .disabled(memoryBusy || !link.connected)
                    Text(step.explained).font(.footnote).foregroundStyle(Theme.dim)
                    if let memory, let words = ExtraMemory.words(memory, step) {
                        Text(words).font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Button("Check the pattern now") { checkMemoryPattern() }
                    .disabled(memoryBusy || !link.connected || memory?.waiting != true)
                Button("Let the clock go again") { releaseMemory() }
                    .disabled(memoryBusy || !link.connected)
                Text("Ends step 2, as a restart of the glasses does. The Extra memory switch under On the glasses holds the clock by itself.").font(.footnote).foregroundStyle(Theme.dim)
                if let memoryNote {
                    Text(memoryNote).font(.footnote).foregroundStyle(.orange)
                }
            } header: {
                Text("Extra memory")
            } footer: {
                Text("A test of memory the glasses have and do not use yet. Do the steps in order, by hand; each needs the one before it to have passed since the glasses last started. Step 5 needs only step 3, or the Extra memory switch on and ready. After each step a copy of the glasses' log goes to your desktop.")
            }
            .task(id: link.connected) {
                if !memoryBusy { memory = link.connected ? try? await link.memoryState() : nil }
                // Step 5 goes on by itself in the glasses: how far it is.
                while link.connected, !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(10))
                    guard !Task.isCancelled, !memoryBusy, memory?.waiting == true else { continue }
                    if let now = try? await link.memoryState(), !memoryBusy {
                        memory = now
                        if !now.waiting, now.running == nil { _ = try? await link.sendLog() }
                    }
                }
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
                Text("Ship mode is each battery cutting itself off, for when the glasses are empty, so that it is not drained further; only a charger brings them back, and they then start as from cold. It is not switched on for an empty battery yet. This tries it once with the charger connected, where it cannot leave the glasses dead, and is taken up within ten seconds while Lens is listening.")
            }

            Section {
                if storageBusy {
                    HStack { ProgressView(); Text("Working on the glasses' storage") }
                }
                Toggle(isOn: Binding(
                    get: { keepsSound },
                    set: { on in if on { keepSound(true) } else { confirmStopKeeping = true } }
                )) {
                    Label("Keep sound on the glasses while the phone is away", systemImage: "waveform.badge.plus")
                }
                .disabled(storageBusy || !link.connected)
                Button(role: .destructive) {
                    confirmForget = true
                } label: {
                    Label("Forget what the glasses are holding", systemImage: "trash")
                }
                .disabled(storageBusy || !link.connected)
                if let storageNote {
                    Text(storageNote).font(.footnote).foregroundStyle(.secondary)
                }
            } footer: {
                Text("On as it comes: Lens switches it on by itself the first time the glasses connect, and the glasses remember it. Sound heard while the phone is away is kept on the glasses' own storage, for hours, and fetched when the phone is back; their settings and compass are saved there too. Off means sound heard away from the phone is lost after a few minutes. The storage was the stock firmware's: its saved data is erased the first time this is on, after the glasses have tested one unused block.")
            }
            .confirmationDialog("Erase the sound the glasses are holding? What the phone has not fetched is lost.", isPresented: $confirmForget, titleVisibility: .visible) {
                Button("Forget it", role: .destructive) { forgetStored() }
            }
            .confirmationDialog("Stop keeping sound on the glasses? Sound heard while the phone is away will then be lost after a few minutes, and what the glasses hold now and the phone has not fetched is erased. Lens will not switch this back on by itself.", isPresented: $confirmStopKeeping, titleVisibility: .visible) {
                Button("Stop and erase", role: .destructive) { keepSound(false) }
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
        .navigationDestination(isPresented: $settingUpCompass) { CompassSetupView() }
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
            offer = try await relay.ioLocalUpdate()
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
                    : "The glasses keep no sound on their storage now. Sound heard while the phone is away is lost after a few minutes."
            } catch {
                storageNote = error.localizedDescription
                if let keeps = try? await link.keepsSound() { keepsSound = keeps }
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

    private func compareBoneMic() {
        boneCompare = .running(nil)
        UIApplication.shared.isIdleTimerDisabled = true
        Task {
            defer { UIApplication.shared.isIdleTimerDisabled = false }
            do {
                let result = try await link.compareBoneMic { state in
                    Task { @MainActor in
                        if case .running = boneCompare { boneCompare = .running(state) }
                    }
                }
                boneCompare = result.phase == .done ? .done(result) : .failed(BoneMicCompare.failure(result.why))
            } catch {
                boneCompare = .failed(error.localizedDescription)
            }
        }
    }

    private func testBoneMic() {
        boneMic = .running(nil)
        UIApplication.shared.isIdleTimerDisabled = true
        Task {
            defer { UIApplication.shared.isIdleTimerDisabled = false }
            do {
                let result = try await link.testBoneMic { state in
                    Task { @MainActor in
                        if case .running = boneMic { boneMic = .running(state) }
                    }
                }
                boneMic = result.phase == .done ? .done(result) : .failed(BoneMicTest.failure(result.why))
            } catch {
                boneMic = .failed(error.localizedDescription)
            }
        }
    }

    /// A radio trial's switch: what the glasses say of it, never kept on the phone.
    private func radioTrial(_ trial: RadioCheck.Trials) -> Binding<Bool> {
        Binding(
            get: { radio?.next.contains(trial) ?? false },
            set: { on in
                guard link.connected, !radioBusy else {
                    radioNote = "Connect the glasses first."
                    return
                }
                radioNote = nil
                Task {
                    do { radio = try await link.chooseRadio(trial, on) } catch { radioNote = error.localizedDescription }
                }
            })
    }

    private func restartForRadio() {
        radioNote = nil
        Task {
            do { try await link.restartForRadio() } catch { radioNote = error.localizedDescription }
        }
    }

    private func memoryStep(_ step: ExtraMemory.Step) {
        memoryBusy = true
        memoryNote = nil
        UIApplication.shared.isIdleTimerDisabled = true
        Task {
            defer {
                memoryBusy = false
                UIApplication.shared.isIdleTimerDisabled = false
            }
            do {
                memory = try await link.memoryStep(step, off: memoryOff) { state in
                    Task { @MainActor in
                        if memoryBusy { memory = state }
                    }
                }
                _ = try? await link.sendLog()
            } catch {
                memoryNote = error.localizedDescription
            }
        }
    }

    private func checkMemoryPattern() {
        memoryBusy = true
        memoryNote = nil
        Task {
            defer { memoryBusy = false }
            do {
                memory = try await link.checkMemoryPattern()
                _ = try? await link.sendLog()
            } catch {
                memoryNote = error.localizedDescription
            }
        }
    }

    private func releaseMemory() {
        memoryBusy = true
        memoryNote = nil
        Task {
            defer { memoryBusy = false }
            do { memory = try await link.releaseMemory() } catch { memoryNote = error.localizedDescription }
        }
    }

    private func readValues() {
        radioBusy = true
        valuesNote = nil
        Task {
            defer { radioBusy = false }
            do {
                let read = try await link.readRadioAndBattery()
                let copy = try await link.sendLog()
                valuesNote = "Read: \(read.lines) lines in the glasses' log. "
                    + (copy.sent ? "A copy is on your desktop." : "Your desktop could not be reached; use Read the glasses' log when it can.")
            } catch {
                valuesNote = error.localizedDescription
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
