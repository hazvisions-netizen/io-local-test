import UIKit

/// Hears from iOS why it started Lens, for the journal (`LaunchNote`).
final class LensLaunch: NSObject, UIApplicationDelegate {
    private static let key = "lastLaunch"

    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        var why = LaunchNote.Reason()
        why.forGlasses = options?[.bluetoothCentrals] != nil
        why.forPlace = options?[.location] != nil
        why.unlocked = application.isProtectedDataAvailable || GlassesLink.shared.enabled
        why.trouble = Crumbs.endedWhileOpening
        let info = Bundle.main.infoDictionary
        let now = LaunchNote(version: "\(info?["CFBundleShortVersionString"] ?? "?") (\(info?["CFBundleVersion"] ?? "?"))", phoneStarted: Self.phoneStarted)
        Task { [why] in
            var why = why
            if !why.forGlasses, !why.forPlace {
                // Whether it comes on the screen is not known yet.
                try? await Task.sleep(for: .seconds(2))
                why.background = application.applicationState == .background
            }
            let defaults = UserDefaults.standard
            let last = defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode(LaunchNote.self, from: $0) }
            LinkJournal.note(now.words(after: last, why), soon: true)
            // Before the first unlock nothing could be read, and nothing is written over it.
            if why.unlocked, let data = try? JSONEncoder().encode(now) { defaults.set(data, forKey: Self.key) }
        }
        return true
    }

    /// When this iPhone was last started.
    private static var phoneStarted: Double {
        var time = timeval(), size = MemoryLayout<timeval>.size
        guard sysctlbyname("kern.boottime", &time, &size, nil, 0) == 0 else { return 0 }
        return Double(time.tv_sec)
    }
}
