import Foundation

/// The small backup a phone makes by itself, against the firmware's own answers.
@MainActor func phoneBackupTests(_ session: GlassesSession) async {
    // The made-up chips are there only when test_lens_link.sh could make them. Two of the regions: all five are a thousand reads over ssh.
    if ProcessInfo.processInfo.environment["LENS_BACKUP_DESK"] != nil { await test("with no relay the phone copies what only these glasses have, each part checked") {
        let desk = PhoneBackupDesk(regions: PhoneBackupDesk.regions.filter { ["factory", "ota_flag"].contains($0.name) })
        let last = try await GlassesBackup.run(link: { session }, desk: desk, patience: .seconds(20), pause: .milliseconds(20)) { _ in }
        try expect(last.done && last.complete == true, "not done: \(last.line)")
        guard let made = await desk.made else { throw RNLink.Failure("nothing was made") }
        try expect(made["factory"]?.count == 0x8000 && made["ota_flag"]?.count == 0x8000 && made.count == 2, "sizes: \(made.mapValues(\.count))")
        try expect(await desk.address == "020000000001", "whose: \(await desk.address ?? "none")")
        // The factory record begins as the made-up glasses' does, not blank.
        try expect(made["factory"]?.contains { $0 != 0xFF } == true, "the factory record is blank")
        try expect(PhoneBackupDesk.regions.reduce(0) { $0 + $1.end - $1.start } == 0x90000, "the regions changed size")
    } }

    await test("a phone's backup does not mix two pairs of glasses, and leaves out an answer that was damaged on the way") {
        let desk = PhoneBackupDesk()
        func said(_ kind: Int, _ json: String, _ data: Data = Data()) -> Data { GlassesBackup.Answer(kind: kind, json: Data(json.utf8), data: data).packed }
        let first = try await desk.next(id: nil, answers: Data())
        try expect(first.requests == [.init(k: 20, j: "{\"s\":0}")], "asked before knowing whose: \(first.requests.count)")
        let begun = try await desk.next(id: nil, answers: said(20, "{\"ok\":1,\"s\":0,\"mac\":\"020000000001\",\"fw\":\"x\"}"))
        let piece = Data(repeating: 7, count: 512), at = 0xFF8000
        let bad = try await desk.next(id: begun.id, answers: said(21, "{\"ok\":1,\"d\":0,\"o\":\(at),\"n\":512,\"c\":1}", piece))
        try expect(bad.progress == 0, "a damaged piece was taken")
        let good = try await desk.next(id: begun.id, answers: said(21, "{\"ok\":1,\"d\":0,\"o\":\(at),\"n\":512,\"c\":\(PhoneBackupDesk.crc32(piece))}", piece))
        try expect(good.progress > 0, "a good piece was not taken")
        let other = try await desk.next(id: nil, answers: said(20, "{\"ok\":1,\"s\":0,\"mac\":\"020000000002\",\"fw\":\"x\"}"))
        try expect(other.failed == true && !other.done, "other glasses were taken for the same")
    }
}
