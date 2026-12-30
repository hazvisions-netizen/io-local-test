import Foundation

/// Leaving the route, and a route that outlasts Lens.
@MainActor func offRouteTests() async {
    await test("off the route a new one is asked for, and without a network that is said and tried again, not waited for") {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        func at(_ seconds: Double) -> Date { start.addingTimeInterval(seconds) }
        var off = OffRoute()
        // Three fixes off it are a wide road or a bad fix.
        for second in 0..<3 { try expect(off.fix(off: 80, at: at(Double(second))) == .guide, "at once") }
        try expect(off.fix(off: 80, at: at(3)) == .away(plan: true) && off.words == "Off route. Finding a new one.", off.words)
        // The position goes on being taken while it is asked, and it is asked once.
        for second in 4..<13 { try expect(off.fix(off: 90, at: at(Double(second))) == .away(plan: false), "asked twice") }
        off.failed(.network, at: at(13))
        try expect(off.words == "Off route. No network.", off.words)
        try expect(off.fix(off: 200, at: at(20)) == .away(plan: false) && off.fix(off: 200, at: at(23)) == .away(plan: true), "tried again after ten seconds")
        try expect(off.words == "Off route. No network.", "it says so until there is a route")
        try expect(off.found() && off == OffRoute(), "the new route is taken")

        // Back on the old route by oneself: it is good again, and a route that comes late is not wanted.
        for second in 30..<34 { _ = off.fix(off: 80, at: at(Double(second))) }
        try expect(off.away && off.fix(off: 10, at: at(34)) == .guide && !off.away, "back on the route")
        try expect(!off.found(), "a late one is taken")
        for second in 40..<44 { _ = off.fix(off: 80, at: at(Double(second))) }
        off.failed(.noWay, at: at(45))
        try expect(off.words == "Off route. No way found from here.", off.words)
        try expect(GlassesWire.separator.count == 1 && NavMap.offRoute(off.words, destination: "City Library").utf8.count <= GlassesWire.Field.nav.capacity, "too long")
    }

    await test("where the wearer was going is kept for half an hour, in no backup, and goes when the route ends") {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("lens-trip-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let trip = TripMemory.Trip(name: "City Library", lat: 45.5189, lon: -122.6793, seen: now)
        try expect(TripMemory(folder: folder).trip(now: now) == nil, "out of nothing")
        TripMemory(folder: folder).save(trip)
        try expect(try folder.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true, "it is in the backup")
        try expect(TripMemory(folder: folder).trip(now: now.addingTimeInterval(1700)) == trip, "not there after Lens began again")
        try expect(TripMemory(folder: folder).trip(now: now.addingTimeInterval(1900)) == nil && TripMemory(folder: folder).trip(now: now) == nil, "an old one is not forgotten")
        TripMemory(folder: folder).save(trip)
        TripMemory(folder: folder).forget()
        try expect(TripMemory(folder: folder).trip(now: now) == nil, "a route that ended")
    }
}
