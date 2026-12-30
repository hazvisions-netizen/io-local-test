import Foundation

/// The io-local that comes inside Lens, and which of the sources is used when.
@MainActor func bundledTests() async {
    let older = "io-local 261228.1000", same = "io-local 261229.2155", newer = "io-local 261230.0800"
    guard let c = try? MadeUp.make(in: fresh()) else { return await test("the made-up stock file") { throw Wrong(what: "not made") } }
    let servers = StandInServers()
    struct Desk: Sendable, Equatable { var version = "io-local 261231.0900" }
    struct Away: LocalizedError { var errorDescription: String? { "The relay is away." } }
    let noRelay: (@Sendable () async throws -> Desk)? = nil

    @MainActor func sources(inLens: String?, onGitHub: String?) throws -> FirmwareSources {
        servers.files = [:]
        servers.latest = ""
        servers.stock = try Data(contentsOf: c.stock)
        servers.instead = { _ in nil }
        if let onGitHub { try servers.publish(c, onGitHub) }
        servers.start()
        let bundled = try inLens.map { try StandInServers.bundle(c, $0, in: fresh()) } ?? BundledFirmware(folder: fresh(), layout: c.layout)
        return FirmwareSources(bundled: bundled, online: StandInServers.releases(cache: try fresh().appendingPathComponent("cache.json"), layout: c.layout))
    }
    @MainActor func quiet() throws { try expect(StandIn.requests.isEmpty, "asked \(StandIn.requests.map { $0.url!.absoluteString })") }
    @MainActor func fails<E: Error & Equatable>(_ wanted: E, _ what: String, _ body: @MainActor () async throws -> Void) async throws {
        do { try await body() } catch let error as E where error == wanted { return } catch { throw Wrong(what: "\(what) stopped with: \(error)") }
        throw Wrong(what: "\(what) was accepted")
    }

    await test("in Lens: newer than the glasses is offered, the same is not, and newer glasses are told so; GitHub is not asked") {
        // A release on GitHub that is newer still is not looked for, and not hinted at.
        let from = try sources(inLens: same, onGitHub: newer)
        let found = try await from.find(relay: noRelay)
        guard let release = found.release, found.desk == nil, found.online == nil, found.note == nil else { throw Wrong(what: "\(found)") }
        try expect(release.version.name == same && release.source == .lens && release.source.words == "Comes with this version of Lens", "\(release)")
        try expect(release.verdict(running: older) == .offer && release.verdict(running: "iOrange 0.1.0") == .offer, "older glasses")
        try expect(release.verdict(running: same) == .current, "the same")
        guard case .ahead(let words) = release.verdict(running: newer), words.contains(newer), words.contains("nothing to update") else { throw Wrong(what: "\(release.verdict(running: newer))") }
        try expect(release.verdict(running: "Strix OS 1.0.8.22") == .notOurs && release.verdict(running: nil) == .wait, "other glasses")
        let payload = try await from.piece(.payload, of: release), mux = try await from.piece(.mux, of: release)
        try expect(try payload == Data(contentsOf: c.payload) && mux == Data(contentsOf: c.mux), "other bytes")
        try quiet()
    }
    await test("in Lens: after the press the newer of the two is offered, with where it is from") {
        for (github, wanted, source) in [(newer, newer, PublishedRelease.Source.github), (older, same, .lens), (same, same, .lens)] {
            let from = try sources(inLens: same, onGitHub: github), found = try await from.find(relay: noRelay, online: true)
            try expect(found.release?.version.name == wanted && found.release?.source == source && found.online?.version.name == github, "\(github): \(found)")
            try expect((found.note != nil) == (source == .lens), "\(found.note ?? "no note")")
            try expect(!StandIn.requests.isEmpty, "GitHub was not asked")
            servers.start()
            let payload = try await from.piece(.payload, of: found.release!)
            try expect(try payload == Data(contentsOf: c.payload) && StandIn.requests.isEmpty == (source == .lens), "the piece")
        }
        let from = try sources(inLens: same, onGitHub: nil)
        try await fails(PublishedRelease.Problem.noRelease, "no release") { _ = try await from.find(relay: noRelay, online: true) }
        try expect(try await from.find(relay: noRelay).release?.source == .lens, "the one in Lens afterwards")
    }
    await test("in Lens: a damaged file is refused, without asking GitHub, and does not hide a good release") {
        for name in ["io-local-payload.bin", "io-local-mux.bin"] {
            for spoil: (Data) -> Data? in [{ flipped($0, 700) }, { Data($0.dropLast()) }, { $0 + Data([0]) }, { _ in nil }] {
                let from = try sources(inLens: newer, onGitHub: same), file = from.bundled.folder!.appendingPathComponent(name)
                let good = try Data(contentsOf: file)
                try files.removeItem(at: file)
                try spoil(good)?.write(to: file)
                try await fails(BundledFirmware.Problem.damaged, name) { _ = try await from.find(relay: noRelay) }
                try await fails(BundledFirmware.Problem.damaged, name) { _ = try await from.forInstall() }
                try quiet()
                try expect(try await from.find(relay: noRelay, online: true).release?.source == .github, "after the press")
            }
        }
        // Spoilt between the offer and the sending.
        let from = try sources(inLens: newer, onGitHub: nil), release = try await from.find(relay: noRelay).release!
        try flipped(Data(contentsOf: c.payload), 900).write(to: from.bundled.folder!.appendingPathComponent("io-local-payload.bin"))
        try await fails(BundledFirmware.Problem.damaged, "a later change") { _ = try await from.piece(.payload, of: release) }
    }
    await test("in Lens: a description without a passed audit, for another stock file or over the slot is refused") {
        let changes: [(inout [String: Any]) -> Void] = [
            { $0["audit"] = nil }, { $0["audit"] = "FAIL" }, { $0["format"] = 2 }, { $0["layout"] = "1.0.9.8" }, { $0["version"] = "io-local test" },
            { text in var stock = text["stock"] as! [String: Any]; stock["sha256"] = String(repeating: "0", count: 64); text["stock"] = stock },
            { text in var piece = text["payload"] as! [String: Any]; piece["size"] = 778_241; text["payload"] = piece },
        ]
        for (index, change) in changes.enumerated() {
            let bundled = try StandInServers.bundle(c, same, in: fresh(), change: change)
            try await fails(BundledFirmware.Problem.unreadable, "change \(index)") { _ = try bundled.release() }
        }
        // What may be missing there may not be missing from a release.
        for name in ["min_lens", "notes", "earlier"] {
            let from = try sources(inLens: nil, onGitHub: nil)
            try servers.publish(c, same, StandInServers.description(c, version: same) { $0[name] = nil })
            try await fails(PublishedRelease.Problem.unreadable, "a release without \(name)") { _ = try await from.online.latest() }
        }
    }
    await test("a Lens without io-local in it asks GitHub at once, as before") {
        let from = try sources(inLens: nil, onGitHub: newer), found = try await from.find(relay: noRelay)
        try expect(!from.bundled.present && found.release?.source == .github && found.release == found.online && found.note == nil, "\(found)")
        try expect(try await from.forInstall().source == .github, "the first install")
    }
    await test("a relay goes first; the one in Lens stands in when it offers none, and GitHub is left alone") {
        let from = try sources(inLens: newer, onGitHub: newer)
        let first = try await from.find(relay: { Desk() })
        try expect(first.desk == Desk() && first.release == nil && first.note == nil, "\(first)")
        let away: @Sendable () async throws -> Desk = { throw Away() }
        let second = try await from.find(relay: away)
        try expect(second.desk == nil && second.release?.source == .lens && second.note?.contains("The relay is away.") == true, "\(second)")
        // The page was left: no answer at all, not another offer.
        do { _ = try await from.find(relay: { () async throws -> Desk in throw CancellationError() }); throw Wrong(what: "went on") } catch is CancellationError {}
        let none = try sources(inLens: nil, onGitHub: newer)
        do { _ = try await none.find(relay: away); throw Wrong(what: "went on") } catch is Away {}
        try quiet()
    }
    await test("a first install with the io-local in Lens asks only RayNeo's server, and a damaged one stops it") {
        let from = try sources(inLens: same, onGitHub: newer), folder = try fresh().appendingPathComponent("work"), glasses = PaperGlasses()
        let install = FirstInstall(glasses: glasses, sources: from, stock: StandInServers.stockFile(c), folder: folder, layout: c.layout, freeSpace: { _ in .max })
        try expect(install.comesWithLens, "not seen")
        await install.begin()
        await install.agree(.download(mobileData: true))
        try expect(install.stage == .ready && install.release?.version.name == same, "\(install.stage)")
        try expect(StandIn.requests.map { $0.url!.host() } == [StandInServers.stockAddress.host()], "\(StandIn.requests)")
        install.decline()
        try flipped(Data(contentsOf: c.payload), 900).write(to: from.bundled.folder!.appendingPathComponent("io-local-payload.bin"))
        servers.start()
        await install.begin()
        await install.agree(.download(mobileData: true))
        guard case .failed(let words) = install.stage, words.contains("in this Lens is damaged") || words.contains("came with this Lens is damaged") else { throw Wrong(what: "\(install.stage)") }
        try quiet()
    }
}
