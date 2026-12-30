import Foundation

/// The io-local that came with this Lens: put there by `ios/bundle-firmware.sh` before the app was built.
/// A Lens built without it has none, and then everything is as if this file were not here.
struct BundledFirmware: Sendable {
    enum Problem: LocalizedError, Equatable {
        case unreadable, damaged

        var errorDescription: String? {
            switch self {
            case .unreadable: "The io-local that came with this Lens does not fit it. Lens does not use it. Update Lens, or install it again."
            case .damaged: "The io-local that came with this Lens is damaged. Lens does not use it. Install Lens again."
            }
        }
    }

    static let description = "io-local-bundled.json"

    var folder = Bundle.main.resourceURL
    var layout = InstallLayout()

    /// Whether there is one at all. Says nothing about its state.
    var present: Bool { file(Self.description).map { FileManager.default.fileExists(atPath: $0.path) } ?? false }

    /// What came with this Lens, with both files looked at whole, or nil when nothing did.
    ///
    /// There is no signature to check, on purpose, and this is the one place where that is decided. The
    /// signature of a release shows that a file from the internet is the maker's. These files are inside
    /// the app, which Apple signs and iOS checks. Everything else a release must pass, they must pass too.
    func release() throws -> PublishedRelease? {
        guard present else { return nil }
        guard let url = file(Self.description), let text = try? Data(contentsOf: url) else { throw Problem.damaged }
        struct Audited: Decodable { let audit: String }
        guard (try? JSONDecoder().decode(Audited.self, from: text))?.audit == "PASS",
              let release = try? PublishedRelease(bundled: text, layout: layout) else { throw Problem.unreadable }
        for name in [PublishedReleases.File.mux, .payload] { _ = try piece(name, of: release) }
        return release
    }

    /// One of the two files, exactly as its description has it.
    func piece(_ name: PublishedReleases.File, of release: PublishedRelease) throws -> Data {
        guard let url = file(name.rawValue), let data = try? Data(contentsOf: url), release.holds(data, as: name, layout) else { throw Problem.damaged }
        return data
    }

    private func file(_ name: String) -> URL? { folder?.appendingPathComponent(name) }
}

/// Where "Update the glasses" and the first install get io-local.
struct FirmwareSources: Sendable {
    var bundled = BundledFirmware()
    var online = PublishedReleases()

    /// What there is to offer. `Desk` is what a relay offers.
    struct Found<Desk: Sendable>: Sendable {
        /// From the relay. It goes before the others.
        var desk: Desk?
        /// Without one from the relay: the one in Lens, or a newer one from GitHub.
        var release: PublishedRelease?
        /// The newest on GitHub, if it was asked, also when it is not the one to offer.
        var online: PublishedRelease?
        /// What the wearer should know about where this comes from.
        var note: String?
    }

    /// GitHub is asked only when this Lens brings no io-local and there is no relay, or when `online`: the
    /// wearer pressed "Look for a newer release".
    func find<Desk: Sendable>(relay: (@Sendable () async throws -> Desk)?, online wanted: Bool = false) async throws -> Found<Desk> {
        var found = Found<Desk>()
        if let relay {
            do {
                found.desk = try await relay()
                return found
            } catch {
                // The page was left, or this Lens has nothing sound to offer in its place.
                if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled { throw error }
                guard let own = try? bundled.release() else { throw error }
                found.release = own
                found.note = "Your relay offers no build now, so this is the one in Lens. \(error.localizedDescription)"
                return found
            }
        }
        if wanted || !bundled.present {
            let newest = try await online.latest()
            found.online = newest
            // One in Lens that is damaged does not stand in the way of a good one from GitHub.
            if let own = try? bundled.release(), own.version >= newest.version {
                found.release = own
                found.note = "There is no newer release on GitHub. The newest there is \(newest.version.name)."
            } else {
                (found.release, found.note) = (newest, nil)
            }
        } else {
            found.release = try bundled.release()
        }
        return found
    }

    /// What a first install uses: the one in Lens, otherwise the newest release.
    func forInstall() async throws -> PublishedRelease {
        if let own = try bundled.release() { return own }
        return try await online.latest()
    }

    func piece(_ file: PublishedReleases.File, of release: PublishedRelease) async throws -> Data {
        switch release.source {
        case .lens: try bundled.piece(file, of: release)
        case .github: try await online.piece(file, of: release)
        }
    }
}
