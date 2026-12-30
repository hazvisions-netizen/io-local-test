import SwiftUI

/// What the Agents page of the glasses needs, what is there of it now, and how to add an agent.
struct AgentsView: View {
    @State private var state: Relay.AgentsState?
    @State private var problem = ""
    @State private var looking = false

    var body: some View {
        Form {
            Section {
                if let state {
                    LabeledContent("Relay", value: "Reached")
                    LabeledContent("Herdr", value: !state.herdr ? "Not found" : state.running ? "Running" : "Found, not running")
                    if state.running {
                        LabeledContent("Agents", value: "\(state.agents)")
                        if state.needsYou > 0 { LabeledContent("Waiting for you", value: "\(state.needsYou)") }
                    }
                }
                if !words.isEmpty { Text(words).font(.callout) }
                Button(looking ? "Checking" : "Check again") { Task { await look() } }.disabled(looking)
            } header: {
                Text("Now")
            }
            Section {
                step(1, "Install Herdr on the computer your relay runs on. It is a program that keeps coding agents in terminal panes.")
                step(2, "Open a terminal on that computer and type herdr.")
                step(3, "In a pane of Herdr, start your agent as you always do: type claude, codex or opencode.")
                if let site = URL(string: "https://herdr.dev") { Link("herdr.dev", destination: site) }
            } header: {
                Text("Add an agent")
            } footer: {
                Text("The agent then shows by itself, on this page and under Agents on the glasses. An agent in another terminal window does not show.")
            }
            Section {
                Text("Agents that run in a terminal can be shown: Claude Code, Codex, OpenCode and others that Herdr knows.")
                Text("The ChatGPT app, and chats in a browser, cannot. They do not run in a terminal, so the relay has no way to read or answer them.")
            } header: {
                Text("Which agents")
            } footer: {
                Text("You can speak to an agent, and answer its questions, from the glasses. Some questions, such as those of OpenCode, are only shown there: answer them on the computer.")
            }
        }
        .onBackdrop()
        .navigationTitle("Coding agents")
        .navigationBarTitleDisplayMode(.inline)
        .task { await look() }
    }

    private func step(_ number: Int, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text("\(number)").font(.body.weight(.semibold)).foregroundStyle(Theme.signal)
            Text(text)
        }
        .accessibilityElement(children: .combine)
    }

    /// What to do next, from what is there now.
    private var words: String {
        guard let state else { return problem }
        if !state.herdr { return "Herdr was not found on the computer of your relay. Start with step 1. If it is installed in a place of its own, set GLASSES_HERDR for the relay to its path." }
        if !state.running { return "Herdr is installed but does not answer. Go on with step 2." }
        if state.agents == 0 { return "Herdr runs, with no agent in it. Go on with step 3." }
        return ""
    }

    private func look() async {
        guard !looking else { return }
        looking = true
        defer { looking = false }
        do {
            guard let relay = Relay.current else { throw RelayError.badURL }
            state = try await relay.agentsState()
            problem = ""
        } catch is CancellationError {
        } catch RelayError.server(404, _) {
            state = nil
            problem = "Your relay is older than this page. Update it to see here what is missing."
        } catch {
            state = nil
            problem = error.localizedDescription
        }
    }
}
