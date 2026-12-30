import SwiftUI
import UIKit

/// The alarms: up to four, that ring on the glasses and on the phone.
struct AlarmsView: View {
    @State private var alarms = WakeAlarms.shared
    @State private var editing: WakeAlarm?
    @Environment(\.scenePhase) private var scene
    // Not UIApplication's own call: the public build is stopped if that call is anywhere in the app.
    @Environment(\.openURL) private var openURL

    var body: some View {
        Form {
            if alarms.underWay {
                Section {
                    Button("Stop") { alarms.stop() }
                    Button("Snooze 9 minutes") { alarms.snooze() }
                } header: {
                    Text(alarms.told == nil ? "Not stopped yet" : alarms.told?.ringing.isEmpty == false ? "Ringing" : "Rings again soon")
                }
            }
            if let told = alarms.told, told.missed != nil {
                Section {
                    LabeledContent("Missed \(WakeAlarm.said(minute: told.missedMinute))") {
                        Button("OK") { alarms.seenMissed() }
                    }
                } footer: {
                    Text("Nobody answered it. An alarm rings four times on the glasses, nine minutes apart. While they are folded or charging it waits for half an hour.")
                }
            }
            Section {
                // Looked at again each minute: one that has rung says so.
                TimelineView(.everyMinute) { clock in
                    VStack(spacing: 0) {
                        ForEach(alarms.list.sorted) { alarm in
                            row(alarm, now: max(clock.date, Date()))
                            if alarm.id != alarms.list.sorted.last?.id { Rule() }
                        }
                    }
                }
                if alarms.list.all.count < WakeAlarm.most {
                    Button("Add an alarm") { editing = fresh() }
                }
            } footer: {
                Text("They ring on the glasses, also with the phone away: a page with the time and a blinking light, for a minute. Press the crown to stop, turn it or tap the side to snooze for 9 minutes. Folded or charging, the light blinks and the alarm waits up to half an hour for you to open them. You can also say \u{201C}set an alarm for seven\u{201D}.")
            }
            if !trouble.isEmpty { Section { ForEach(trouble, id: \.self) { Text($0).font(.callout) } } }
            if alarms.allowed == false {
                Section {
                    Button("Open the notification settings") {
                        if let url = URL(string: UIApplication.openNotificationSettingsURLString) { openURL(url) }
                    }
                } footer: {
                    Text("Lens may not show notifications with sound, so the iPhone does not ring with the glasses.")
                }
            } else {
                Section {
                    EmptyView()
                } footer: {
                    Text("The iPhone rings too, for half a minute, also with Lens closed. The silent switch and a Focus mute it. Keep the alarm in Apple's Clock app for what must wake you.")
                }
            }
        }
        .onBackdrop()
        .navigationTitle("Alarms")
        .sheet(item: $editing) { AlarmEditor(alarm: $0).environment(\.foldSide, .whole) }
        .task { await alarms.readAllowed() }
        .onChange(of: scene) { _, now in if now == .active { Task { await alarms.readAllowed() } } }
    }

    private func row(_ alarm: WakeAlarm, now: Date) -> some View {
        let calendar = Calendar.autoupdatingCurrent
        let on = alarm.next(after: now, calendar: calendar) != nil
        let when = alarm.when(now: now, calendar: calendar)
        return HStack {
            Button { editing = alarm } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(WakeAlarm.said(minute: alarm.minute)).font(Theme.readout(.title2)).foregroundStyle(on ? .white : Theme.dim)
                    Text(alarm.name.isEmpty ? when : "\(alarm.name) - \(when)").font(.footnote).foregroundStyle(Theme.dim)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Changes this alarm")
            Toggle("On", isOn: Binding(get: { on }, set: { alarms.set(alarm, on: $0) })).labelsHidden()
        }
    }

    private var trouble: [String] {
        guard !alarms.tooOld else { return ["The firmware on these glasses has no alarms yet. Only the iPhone rings."] }
        guard let told = alarms.told else {
            return alarms.list.all.isEmpty ? [] : ["The glasses are not connected. They ring what they were last given."]
        }
        var words: [String] = []
        if !told.clock { words.append("The glasses do not know the time yet, so nothing rings on them.") }
        if !told.saved { words.append("Not saved on the glasses yet: a restart now would lose them.") }
        return words
    }

    /// The next full hour, once.
    private func fresh() -> WakeAlarm {
        var alarm = WakeAlarm(minute: (Calendar.autoupdatingCurrent.component(.hour, from: Date()) + 1) % 24 * 60)
        alarm.setNext(after: Date(), calendar: .autoupdatingCurrent)
        return alarm
    }
}

/// One alarm: its time, its days, its name.
struct AlarmEditor: View {
    @State var alarm: WakeAlarm
    @State private var problem: String?
    @Environment(\.dismiss) private var dismiss

    private var isNew: Bool { !WakeAlarms.shared.list.all.contains { $0.id == alarm.id } }

    private var time: Binding<Date> {
        let calendar = Calendar.autoupdatingCurrent
        return Binding {
            calendar.date(bySettingHour: alarm.minute / 60, minute: alarm.minute % 60, second: 0, of: Date()) ?? Date()
        } set: { date in
            let parts = calendar.dateComponents([.hour, .minute], from: date)
            alarm.minute = (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    DatePicker("Time", selection: time, displayedComponents: .hourAndMinute)
                        .datePickerStyle(.wheel)
                        .labelsHidden()
                        .frame(maxWidth: .infinity)
                }
                Section {
                    HStack(spacing: 6) {
                        ForEach(0..<7, id: \.self) { day in
                            let on = alarm.days >> day & 1 == 1
                            Button { alarm.days ^= 1 << day } label: {
                                Text(String(WakeAlarm.dayNames[day].prefix(2)))
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(on ? .black : .white)
                                    .frame(maxWidth: .infinity, minHeight: 44)
                                    .background(on ? Theme.signal : Theme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(WakeAlarm.dayNames[day])
                            .accessibilityAddTraits(on ? .isSelected : [])
                        }
                    }
                } footer: {
                    Text(alarm.days == 0 ? "No day chosen: it rings once, the next time it is \(WakeAlarm.said(minute: alarm.minute))." : WakeAlarm.said(days: alarm.days))
                }
                Section {
                    TextField("Name", text: $alarm.name)
                } footer: {
                    Text(problem ?? "The name is shown on the iPhone only.")
                }
                if !isNew {
                    Section {
                        Button("Delete", role: .destructive) {
                            WakeAlarms.shared.remove(alarm.id)
                            dismiss()
                        }
                    }
                }
            }
            .onBackdrop()
            .navigationTitle(isNew ? "New alarm" : "Alarm")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Save") { save() } }
            }
        }
    }

    private func save() {
        var made = alarm
        made.name = made.name.trimmingCharacters(in: .whitespaces)
        if made.days != 0 { made.day = 0 }
        made.setNext(after: Date(), calendar: .autoupdatingCurrent)
        problem = WakeAlarms.shared.put(made)
        if problem == nil { dismiss() }
    }
}
