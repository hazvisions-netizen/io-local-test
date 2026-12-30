import Foundation

/// Sound for the relay: packed small, and kept until the relay has it.
@MainActor func keptSoundTests() async {
    func place() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("lens-kept-\(UUID().uuidString)") }

    /// Something like a voice: a buzz that glides, louder and softer, with a little noise.
    func voice(_ count: Int) -> [Int16] {
        var phase = 0.0, noise: UInt32 = 1
        return (0..<count).map { at in
            let t = Double(at) / 16_000
            phase += 2 * .pi * (120 + 40 * sin(t * 5)) / 16_000
            noise = noise &* 1_664_525 &+ 1_013_904_223
            let buzz = (1...12).reduce(0.0) { $0 + sin(phase * Double($1)) / Double($1) }
            return Int16(buzz * 6000 * (0.55 + 0.45 * sin(t * 9)) + Double(noise >> 24) - 128)
        }
    }

    func unpacked(_ file: Data) -> [Int16] { PackedSound.samples(file) }

    func ratio(_ from: [Int16], _ to: [Int16]) -> Double {
        var signal = 0.0, wrong = 0.0
        for (a, b) in zip(from, to) {
            signal += Double(a) * Double(a)
            wrong += (Double(a) - Double(b)) * (Double(a) - Double(b))
        }
        return 10 * log10(signal / max(wrong, 1))
    }

    await test("a sentence goes to the relay as a quarter of its bytes, with its length and its sound kept") {
        for count in [1, 2, 505, 506, 16_000 * 8 + 77] {
            let samples = voice(count)
            let file = PackedSound.packed(GlassesAudio.wav(samples))
            let back = unpacked(file)
            try expect(back.count == count, "\(count) samples came back as \(back.count)")
            try expect(back[0] == samples[0], "the first sample is as it was")
            if count > 1000 {
                let db = ratio(samples, back)
                try expect(db > 25, "packed, the noise is only \(db) dB under the voice")
                let hour = Double(file.count) / (Double(count) / 16_000) * 3600 / 1e6
                try expect(hour < 29.4, "\(hour) MB for an hour of speech")
                print("     \(String(format: "%.1f", db)) dB; an hour of speech is \(String(format: "%.1f", hour)) MB, was 115.2")
                // Packed again after being unpacked, as the glasses' own sound is: no worse than that again.
                let twice = ratio(back, unpacked(PackedSound.packed(GlassesAudio.wav(back))))
                try expect(twice > 25, "a second time adds noise \(twice) dB under the voice")
            }
        }
    }

    await test("what is no plain sound, or is packed already, is left as it is") {
        let packed = PackedSound.packed(GlassesAudio.wav(voice(4000)))
        try expect(PackedSound.packed(packed) == packed, "packed twice")
        try expect(PackedSound.samples(GlassesAudio.wav(voice(4000))) == voice(4000), "the samples of a plain file")
        try expect(PackedSound.samples(packed.prefix(700)).count == 1010, "a file cut short")
        try expect(PackedSound.seconds(packed) == 0.25 && PackedSound.seconds(GlassesAudio.wav(voice(4000))) == 0.25, "its length in seconds")
        for other in [Data(), Data("not sound".utf8), Data(repeating: 7, count: 300), GlassesAudio.wav([])] {
            try expect(PackedSound.packed(other) == other && PackedSound.seconds(other) == 0, "\(other.count) bytes were changed")
            try expect(PackedSound.samples(other).isEmpty, "sound in \(other.count) bytes that are none")
        }
    }

    /// Asked of the disk, not of what a URL remembers.
    func out(_ folder: URL) -> Bool { (try? URL(fileURLWithPath: folder.path).resourceValues(forKeys: [.isExcludedFromBackupKey]))?.isExcludedFromBackup == true }

    await test("sound, scripts and pieces are in no iPhone backup, also in folders an older Lens made without the mark") {
        let base = place()
        defer { try? FileManager.default.removeItem(at: base) }
        for name in KeptFolder.names where name != "trip" { try FileManager.default.createDirectory(at: base.appendingPathComponent(name), withIntermediateDirectories: true) }
        try FileManager.default.createDirectory(at: base.appendingPathComponent("Dashboards"), withIntermediateDirectories: true)
        try expect(!out(base.appendingPathComponent("glasses-audio")), "out before it was marked")
        KeptFolder.keepAllOut(in: base)
        for name in KeptFolder.names where name != "trip" { try expect(out(base.appendingPathComponent(name)), "\(name) is in the backup") }
        try expect(!out(base.appendingPathComponent("Dashboards")) && !FileManager.default.fileExists(atPath: base.appendingPathComponent("trip").path), "more was done than asked")

        // Each by itself, new, and found there without the mark.
        for old in [false, true] {
            func folder(_ name: String) throws -> URL {
                let url = base.appendingPathComponent("\(name)-\(old)")
                if old { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
                return url
            }
            let sound = try folder("sound"), scripts = try folder("scripts"), pieces = try folder("pieces"), said = try folder("said")
            _ = GlassesAudio.Store(folder: sound)
            _ = try ScriptFiles(folder: scripts)
            _ = try PieceShelf(folder: pieces).add(GlassesAudio.wav(voice(600)), meeting: "m", seq: 0, at: Date())
            try expect(SentenceShelf(folder: said).add(kept(1), Data([1])), "not written")
            for one in [sound, scripts, pieces, said] { try expect(out(one), "\(one.lastPathComponent) is in the backup") }
        }
    }

    await test("titles of reminders and meetings move out of the settings into a file, once, and nothing is lost") {
        let folder = place(), name = "lens-titles-\(UUID().uuidString)", defaults = UserDefaults(suiteName: name)!
        defer {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: folder)
        }
        let then = Date(timeIntervalSince1970: 1_700_000_000)
        let fresh = try DayTitles(folder: folder, defaults: defaults).now()
        try expect(fresh == .init() && !FileManager.default.fileExists(atPath: folder.path), "a new install")
        func older(_ title: String, _ id: String, _ prepped: [String]) throws {
            var ledger = RelayTodos.Ledger()
            ledger.note(title, id, then)
            defaults.set(try JSONEncoder().encode(ledger), forKey: DayTitles.oldLedger)
            defaults.set(prepped, forKey: DayTitles.oldPrepped)
        }
        func gone() -> Bool { defaults.object(forKey: DayTitles.oldLedger) == nil && defaults.object(forKey: DayTitles.oldPrepped) == nil }
        try older("Call Ann", "a", ["Standup|1"])
        let titles = DayTitles(folder: folder, defaults: defaults)
        let moved = try titles.now()
        try expect(moved.ledger.links["call ann"]?.reminder == "a" && moved.prepped == ["Standup|1"], "not moved")
        try expect(gone() && out(folder), "still in the settings, or in the backup")
        try titles.change { $0.prepped.append("Review|2") }
        // An older Lens was used in between, and wrote its own again.
        try older("Pay rent", "b", ["Standup|1", "Lunch|3"])
        let both = try DayTitles(folder: folder, defaults: defaults).now()
        try expect(both.ledger.links.count == 2 && both.prepped == ["Lunch|3", "Standup|1", "Review|2"] && gone(), "\(both)")
        let again = try DayTitles(folder: folder, defaults: defaults).now()
        try expect(again == both, "not on the disk")
    }

    await test("titles that cannot be moved to a file stay in the settings, and are not written over") {
        let blocked = place(), name = "lens-titles-\(UUID().uuidString)", defaults = UserDefaults(suiteName: name)!
        defer {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: blocked)
        }
        // A file where the folder should be.
        try Data().write(to: blocked)
        defaults.set(["Standup|1"], forKey: DayTitles.oldPrepped)
        let titles = DayTitles(folder: blocked, defaults: defaults)
        let stayed = try titles.now().prepped
        try expect(stayed == ["Standup|1"] && defaults.stringArray(forKey: DayTitles.oldPrepped) == ["Standup|1"], "lost")
        try? titles.change { $0.prepped.append("Review|2") }
        let more = try titles.now().prepped
        try expect(more.count == 2, "forgotten while Lens runs")
    }

    func kept(_ number: Int) -> SentenceShelf.Kept {
        .init(id: "clip-\(number)", at: Date(timeIntervalSince1970: 1_700_000_000 + Double(number)), known: false, own: number == 2 ? "0-1.5" : nil)
    }

    await test("sentences on the disk are there after a restart, oldest first, and in no backup") {
        let folder = place()
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = SentenceShelf(folder: folder)
        for number in [2, 1, 3] { try expect(first.add(kept(number), Data([UInt8(number), 0x0A, 9])), "one was not written") }
        let again = SentenceShelf(folder: folder)
        try expect(again.ids == ["clip-1", "clip-2", "clip-3"], "\(again.ids)")
        try expect(again.oldest(but: ["clip-1"])?.kept == kept(2) && again.oldest(but: ["clip-1"])?.sound == Data([2, 0x0A, 9]), "the second is not whole")
        try expect(try folder.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true, "it is in the backup")
        // One that was spoilt is let go, not tried for ever.
        try Data("junk".utf8).write(to: folder.appendingPathComponent(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()[0]))
        try expect(again.oldest()?.kept.id == "clip-2" && again.count == 2, "a spoilt file stands in the way")
        again.clear()
        try expect(SentenceShelf(folder: folder).count == 0, "something is left")
    }

    /// A relay that is there or not, and all that was said to the wearer.
    @MainActor final class Desk {
        var up = false, ready = true, refuses: Set<String> = []
        var taken: [String] = [], tries = 0, waits: [Double] = [], said: [SentenceKeeper.Said] = []
        func keeper(_ shelf: SentenceShelf) -> SentenceKeeper {
            SentenceKeeper(shelf: shelf, pause: { self.waits.append($0); try? await Task.sleep(for: .milliseconds(5)) }, send: { kept, _ in
                self.tries += 1
                if !self.ready { return .notNow }
                if !self.up { throw RelayError.unreachable }
                if self.refuses.contains(kept.id) { throw RelayError.server(400, "no") }
                self.taken.append(kept.id)
                return .taken
            }, say: { self.said.append($0) })
        }
        func until(_ what: String, _ holds: () -> Bool) async throws {
            for _ in 0..<400 where !holds() { try await Task.sleep(for: .milliseconds(5)) }
            try expect(holds(), "\(what): never; taken \(taken), said \(said)")
        }
    }

    await test("while the relay is away what is said is kept, said once, and sent in order when it is back") {
        let folder = place(), desk = Desk()
        defer { try? FileManager.default.removeItem(at: folder) }
        let shelf = SentenceShelf(folder: folder), keeper = desk.keeper(shelf)
        try expect(keeper.keep(kept(1), Data([1])) && keeper.keep(kept(2), Data([2])), "the first are sent live")
        keeper.missed("clip-1")
        try expect(desk.said.isEmpty, "one miss is not worth a word")
        keeper.missed("clip-2")
        try expect(desk.said == [.away] && keeper.away, "\(desk.said)")
        for number in 3...6 { try expect(!keeper.keep(kept(number), Data([3])), "sent live to a relay that is away") }
        try await desk.until("it goes on trying") { desk.waits.count >= 6 }
        try expect(Array(desk.waits.prefix(5)) == [3, 10, 30, 60, 60], "waits \(desk.waits.prefix(5))")
        try expect(desk.said == [.away] && shelf.count == 6, "said \(desk.said), \(shelf.count) kept")
        desk.up = true
        desk.refuses = ["clip-4"]
        try await desk.until("all of it sent") { shelf.count == 0 }
        try expect(desk.taken == ["clip-1", "clip-2", "clip-3", "clip-5", "clip-6"], "\(desk.taken)")
        try expect(desk.said == [.away, .back] && !keeper.away, "\(desk.said)")
        try expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty, "sound is left on the phone")
        // The next one is sent live again, and leaves the disk as soon as the relay has it.
        try expect(keeper.keep(kept(7), Data([7])) && shelf.count == 1, "not on the disk before it is sent")
        keeper.answered("clip-7")
        try expect(shelf.count == 0 && desk.taken.count == 5, "it stayed, or went twice")
    }

    await test("what was kept when iOS ended Lens goes at the next start, and waits for a day to go into") {
        let folder = place(), desk = Desk()
        defer { try? FileManager.default.removeItem(at: folder) }
        do {
            let shelf = SentenceShelf(folder: folder)
            _ = shelf.add(kept(1), Data([1]))
        }
        desk.up = true
        desk.ready = false
        let shelf = SentenceShelf(folder: folder), keeper = desk.keeper(shelf)
        try await desk.until("it asks") { desk.tries >= 2 }
        try expect(shelf.count == 1 && desk.said.isEmpty && !keeper.away, "not now is not away")
        desk.ready = true
        try await desk.until("it goes") { desk.taken == ["clip-1"] && shelf.count == 0 }
    }

    await test("one being sent live is not sent from the disk as well, and one left out goes later") {
        let folder = place(), desk = Desk()
        defer { try? FileManager.default.removeItem(at: folder) }
        desk.up = true
        let shelf = SentenceShelf(folder: folder), keeper = desk.keeper(shelf)
        _ = keeper.keep(kept(1), Data([1]))
        _ = keeper.keep(kept(2), Data([2]))
        keeper.later("clip-2")
        try await desk.until("the one left out") { desk.taken == ["clip-2"] }
        try await Task.sleep(for: .milliseconds(40))
        try expect(desk.taken == ["clip-2"] && shelf.ids == ["clip-1"], "\(desk.taken)")
        keeper.missed("clip-1")
        try await desk.until("then the other") { shelf.count == 0 }
    }

    await test("when there is no more room the first words stay, the wearer is told once, and switched off nothing is kept") {
        let folder = place(), desk = Desk()
        defer { try? FileManager.default.removeItem(at: folder) }
        let shelf = SentenceShelf(folder: folder, room: 2400), keeper = desk.keeper(shelf)
        keeper.missed("none")
        keeper.missed("none")
        for number in 1...5 { _ = keeper.keep(kept(number), Data(repeating: 1, count: 1000)) }
        try expect(shelf.ids == ["clip-1", "clip-2"], "\(shelf.ids)")
        try expect(desk.said == [.away, .full], "\(desk.said)")
        keeper.forget()
        try expect(shelf.count == 0 && desk.said == [.away, .full, .back], "\(desk.said)")
        desk.up = true
        try await Task.sleep(for: .milliseconds(40))
        try expect(desk.taken.isEmpty, "sent after it was switched off: \(desk.taken)")
    }
}
