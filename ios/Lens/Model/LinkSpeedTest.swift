import SwiftUI
import UIKit

/// The link speed test that Maintenance starts: a few seconds of bytes each way, then the
/// figures on the screen and in the desktop's log. Kept outside the screen so there is only one.
@MainActor
@Observable
final class LinkSpeedTest {
    static let shared = LinkSpeedTest()

    enum State: Equatable {
        case idle
        /// Which way is being measured.
        case running(String)
        case done(GlassesLinkSpeed.Result)
        case failed(String)
    }

    private(set) var state = State.idle
    private var task: Task<Void, Never>?

    var running: Bool { task != nil }

    func start(link: GlassesLink) {
        guard task == nil else { return }
        state = .running("Starting")
        UIApplication.shared.isIdleTimerDisabled = true
        task = Task { [weak self] in
            do {
                let result = try await GlassesLinkSpeed.measure(try link.storageSession()) { stage in
                    Task { @MainActor in
                        if case .running = self?.state { self?.state = .running(stage) }
                    }
                }
                // The journal goes to the desktop's phone log by itself a moment later.
                LinkJournal.note(result.line)
                self?.state = .done(result)
            } catch is CancellationError {
                self?.state = .idle
            } catch {
                LinkJournal.note("link speed: the test failed (\(error.localizedDescription))")
                self?.state = .failed(error.localizedDescription)
            }
            UIApplication.shared.isIdleTimerDisabled = false
            self?.task = nil
        }
    }
}
