import EventKit
import SwiftUI

/// `PhoneAhead` joined to the rest of the app, for `Ahead`: the calendar, Reminders, the weather and the text kept on this phone.
@MainActor
enum AheadOnPhone {
    static let mind: PhoneAhead = {
        let setup = PhoneBrain.shared.setup
        let folder = (FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory)
            .appendingPathComponent("ahead", isDirectory: true)
        return PhoneAhead(.init(
            ai: { setup.ai() },
            settings: { .init(words: setup.kept.usesWords == true && BrainMode.isPhone, terms: setup.kept.terms ?? []) },
            day: { await DashboardFeed.shared.phoneDay() },
            heard: { from, to in try await MainActor.run { try KeptRunner.shared.text() }.lines(from: from, to: to) },
            done: { await Self.done() },
            past: { await PhoneMeetings.shared.past() },
            store: DayStore(folder: folder)))
    }()

    static func briefing() async -> Ahead.Briefing { Ahead.Briefing(lines: await mind.briefing().lines) }

    static func nudges() async -> [Ahead.Nudge] {
        await mind.keepUp()
        return await mind.open().map { .init(id: $0.id, what: $0.text, since: ISO8601DateFormatter().string(from: $0.since), who: $0.who) }
    }

    /// Done ticks off the reminder it was, too. Returns what went wrong, if anything did.
    static func settle(_ id: String, _ answer: Ahead.Answer) async -> String? {
        do {
            guard let text = try await mind.settle(id, .init(rawValue: answer.rawValue) ?? .later) else { return "That is not open any more." }
            if answer == .done {
                for one in await DayKeeper.shared.upcoming() where AheadRules.sameJob(one.title, text) { try? await DayKeeper.shared.done(title: one.title) }
            }
            return nil
        } catch {
            return "Lens could not write to its own storage on this phone."
        }
    }

    /// With the text goes what was made of it.
    static func forget() async throws { try await mind.forget() }

    static func forget(_ days: [Date]) async throws { try await mind.forget(Set(days.map { DayNotes.key($0) })) }

    /// Ticked off in the last month. Reminders answers on a thread of its own, so nothing in here may belong to the main actor.
    private nonisolated static func done() async -> [(title: String, at: Date)] {
        guard EKEventStore.authorizationStatus(for: .reminder) == .fullAccess else { return [] }
        let store = EKEventStore()
        let ended = store.predicateForCompletedReminders(withCompletionDateStarting: Date() - 30 * 86_400, ending: nil, calendars: nil)
        return await withCheckedContinuation { (back: CheckedContinuation<[(title: String, at: Date)], Never>) in
            store.fetchReminders(matching: ended) { @Sendable found in
                back.resume(returning: (found ?? []).compactMap { one in one.completionDate.map { (title: one.title ?? "", at: $0) } })
            }
        }
    }
}

/// What is brought up without being asked for, in Settings, with no relay.
struct AheadPhoneSection: View {
    @State private var ahead = Ahead.shared
    @State private var words = PhoneBrain.shared.setup.kept.usesWords == true

    private var setup: PhoneSetup { PhoneBrain.shared.setup }

    var body: some View {
        Section {
            Toggle("Morning briefing", isOn: $ahead.briefingOn)
            Toggle("Evening summary", isOn: $ahead.eveningOn)
            Toggle("A nudge about what is still open", isOn: $ahead.nudgesOn)
            Toggle("A card before a meeting", isOn: $ahead.prepOn)
            Toggle("Use what was said", isOn: $words)
                .onChange(of: words) { _, now in setup.kept.usesWords = now ? true : nil }
                .disabled(!setup.usesAccount && !words)
            NavigationLink("Today") { AheadTodayView() }
        } header: {
            Text("Brought up for you")
        } footer: {
            Text("The briefing comes once, when the glasses first connect after 5 in the morning: what is due, the first thing on your calendar and the weather. The summary comes once after 8 in the evening. The card comes ten minutes before a calendar entry with other people in it. They are put together on this iPhone, from the calendar and the weather if you switched those on above, and from Reminders.\n\n"
                 + "With \u{201C}Use what was said\u{201D} on, the text of the day goes to \(setup.usesAccount ? setup.kept.ai.provider.label : "your AI provider") once a day, and again when more is added to it later. \u{201C}Look back on today now\u{201D} under Today sends it again each time you press it, if anything new was heard. What you promised, what was promised to you, what was decided and which dates came up are kept from it on this iPhone. The nudge is made only of that: one thing a day that you said you would do. It needs an AI key of your own, and the text of the day: see \u{201C}Keep the text of everything heard\u{201D} under This phone. Off, nothing that was said is sent for any of this.")
        }
    }
}

/// This morning's lines, this evening's, and what is still open, to read again.
struct AheadTodayView: View {
    @State private var ahead = Ahead.shared
    @State private var evening: DayStore.Made?
    @State private var working = false
    @State private var problem: String?

    var body: some View {
        List {
            if let problem { Text(problem).foregroundStyle(.orange) }
            Section("This morning") {
                if let lines = ahead.todays?.lines {
                    ForEach(lines, id: \.self) { Text($0) }
                    // The last line may be the weather.
                    if DashboardFeed.shared.weatherEnabled { WeatherCredit() }
                } else {
                    Text("Nothing yet.").foregroundStyle(Theme.dim)
                }
            }
            Section {
                if let evening { ForEach(evening.lines, id: \.self) { Text($0) } } else { Text("Nothing yet.").foregroundStyle(Theme.dim) }
                Button(working ? "Looking back" : "Look back on today now") {
                    working = true
                    Task {
                        evening = await AheadOnPhone.mind.evening(again: true)
                        working = false
                    }
                }
                .disabled(working)
            } header: {
                Text(evening.map { "The evening of \((DayNotes.start($0.day) ?? $0.at).formatted(date: .abbreviated, time: .omitted))" } ?? "The evening")
            }
            if ahead.nudgesOn {
                Section("Still open") {
                    if ahead.nudges.isEmpty { Text("Nothing.").foregroundStyle(Theme.dim) }
                    ForEach(ahead.nudges) { nudge in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(nudge.what)
                            if let since = nudge.sinceDate {
                                Text("since \(since.formatted(.dateTime.weekday(.wide).month().day()))" + (nudge.who.map { " \u{B7} \($0)" } ?? "")).font(.footnote).foregroundStyle(Theme.dim)
                            }
                            HStack(spacing: 18) {
                                Button("Done") { answer(nudge, .done) }
                                Button("Later") { answer(nudge, .later) }
                                Button("Drop") { answer(nudge, .drop) }
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                }
            }
        }
        .onBackdrop()
        .navigationTitle("Today")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            evening = await AheadOnPhone.mind.lastEvening
            await ahead.refresh()
        }
    }

    private func answer(_ nudge: Ahead.Nudge, _ answer: Ahead.Answer) {
        Task { problem = await ahead.answer(nudge, answer) }
    }
}
