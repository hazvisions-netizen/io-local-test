import Foundation
import Observation

/// What the wearer says to ask something while Lens listens all day: "Hey Claude", or a phrase
/// chosen in Settings. The desktop finds it in what was heard and keeps its own copy; the one
/// here is the last it accepted, for showing and for telling a desktop that has lost it.
@MainActor
@Observable
final class WakePhrase {
    static let shared = WakePhrase()
    nonisolated static let usual = "Hey Claude"

    private static let key = "wakePhrase"

    /// The phrase in force.
    private(set) var phrase = UserDefaults.standard.string(forKey: WakePhrase.key) ?? WakePhrase.usual
    /// What came of the last change, for under the field: saved, or why not.
    private(set) var status = ""
    private(set) var saving = false
    @ObservationIgnored private var started = false

    /// Tells the desktop the phrase once it can be reached. With none chosen on this phone, a new
    /// install for one, the desktop's is taken instead.
    func start() {
        guard !started else { return }
        started = true
        Task {
            while !Task.isCancelled {
                if await settled() { return }
                try? await Task.sleep(for: .seconds(60))
            }
        }
    }

    private func settled() async -> Bool {
        guard let relay = Relay.current, !saving else { return false }
        let chosen = UserDefaults.standard.string(forKey: Self.key)
        do {
            let answer = if let chosen { try await relay.saveWakePhrase(chosen) } else { try await relay.wakePhrase() }
            // Changed by hand meanwhile: that one is to be the last the desktop hears.
            guard !saving, chosen == UserDefaults.standard.string(forKey: Self.key) else { return false }
            keep(answer)
            return true
        } catch RelayError.server(400, let why) {
            status = why
            return true
        } catch {
            return false
        }
    }

    /// Asks the desktop to use another phrase; nothing typed is "Hey Claude". A refusal leaves the old one.
    func choose(_ typed: String) async {
        guard !saving else { return }
        saving = true
        defer { saving = false }
        let wanted = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            guard let relay = Relay.current else { throw RelayError.badURL }
            keep(try await relay.saveWakePhrase(wanted.isEmpty ? Self.usual : wanted))
            status = "Saved. Say \u{201C}\(phrase)\u{201D}."
        } catch {
            let why = if case RelayError.server(404, _) = error {
                "The desktop's relay is too old for this. Restart it and try again."
            } else {
                error.localizedDescription
            }
            status = "\(why) It is still \u{201C}\(phrase)\u{201D}."
        }
    }

    private func keep(_ accepted: String) {
        phrase = accepted
        UserDefaults.standard.set(accepted, forKey: Self.key)
    }
}

extension Relay {
    func wakePhrase() async throws -> String {
        let reply: [String: String] = try await send(request("/api/wake-phrase"), timeout: 20)
        return reply["phrase"] ?? WakePhrase.usual
    }

    /// Returns the phrase as the desktop keeps it. One it will not have is a 400 with the reason.
    func saveWakePhrase(_ phrase: String) async throws -> String {
        var request = try request("/api/wake-phrase", method: "PUT")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let reply: [String: String] = try await send(request, body: try JSONEncoder().encode(["phrase": phrase]), timeout: 20)
        return reply["phrase"] ?? phrase
    }
}
