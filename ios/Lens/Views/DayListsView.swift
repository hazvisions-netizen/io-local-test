import SwiftUI
import UIKit

/// Which reminder lists and which calendars the glasses show, and what iOS does not allow. It stands in the dashboard
/// section of the settings.
struct DayListsRows: View {
    @State private var day = DayKeeper.shared
    @State private var feed = DashboardFeed.shared

    var body: some View {
        if let problem = feed.calendarProblem { AccessProblem(words: problem, access: day.calendar) { await feed.setCalendar(true) } }
        if feed.calendarEnabled, day.calendar == .full {
            NavigationLink("Calendars") { CalendarsPage() }
        }
        Toggle("Show Apple Reminders as my to-dos", isOn: Binding(
            get: { day.remindersOn },
            set: { on in Task { await day.setReminders(on) } }
        ))
        if day.remindersOn {
            if let problem = day.reminders.problem(.reminders) { AccessProblem(words: problem, access: day.reminders) { await day.askReminders() } }
            if let trouble = day.trouble { Label(trouble, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.orange) }
            if day.reminders == .full { NavigationLink("Reminder lists") { ReminderListsPage() } }
        }
    }
}

/// What is wrong, and the way to put it right from here.
private struct AccessProblem: View {
    let words: String
    let access: DayAccess
    let ask: () async -> Void

    var body: some View {
        Label(words, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.orange)
        if access == .notAsked {
            Button("Allow access") { Task { await ask() } }
        } else if access != .restricted, let settings = URL(string: UIApplication.openSettingsURLString) {
            Link("Open Settings", destination: settings)
        }
    }
}

private struct ReminderListsPage: View {
    @State private var day = DayKeeper.shared

    var body: some View {
        Form {
            Section {
                ForEach(day.lists) { list in
                    Toggle(isOn: Binding(get: { day.shows(list) }, set: { day.show(list, $0) })) { Named(item: list) }
                }
            } header: {
                Text("On the glasses")
            } footer: {
                Text("What has a date comes first, the soonest at the top, up to two weeks ahead. Tick one off on the glasses and it is completed in Reminders. Without the phone near, the glasses keep the tick and tell the phone later; they forget it if they are switched off before.")
            }
            Section {
                Picker("New ones go to", selection: Binding(get: { day.newList }, set: { if let list = $0 { day.setNew(list) } })) {
                    if day.newList == nil { Text("None").tag(DayPick.Item?.none) }
                    ForEach(day.lists) { Text($0.name).tag(Optional($0)) }
                }
            } footer: {
                Text("What you tell your glasses to remind you of is added to this list.")
            }
        }
        .onBackdrop()
        .navigationTitle("Reminder lists")
    }
}

private struct CalendarsPage: View {
    @State private var day = DayKeeper.shared

    var body: some View {
        Form {
            Section {
                ForEach(day.calendars) { one in
                    Toggle(isOn: Binding(get: { day.shows(calendar: one) }, set: { day.show(calendar: one, $0) })) { Named(item: one) }
                }
            } footer: {
                Text("A calendar you add later is shown until you switch it off. What was cancelled, and what you declined, is not shown.")
            }
        }
        .onBackdrop()
        .navigationTitle("Calendars")
    }
}

private struct Named: View {
    let item: DayPick.Item

    var body: some View {
        VStack(alignment: .leading) {
            Text(item.name)
            if !item.account.isEmpty { Text(item.account).font(.footnote).foregroundStyle(Theme.dim) }
        }
    }
}
