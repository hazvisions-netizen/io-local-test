import Foundation

/// A folder of Lens's own for what must outlast Lens itself: on this phone only, in no backup, and
/// readable by nobody before the phone was unlocked once after it was switched on.
enum KeptFolder {
    #if os(iOS)
    static let writing: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
    #else
    static let writing: Data.WritingOptions = .atomic
    #endif

    /// Where such folders are.
    static var base: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
    }

    /// Makes the folder. One that is there already, perhaps from an older Lens, is kept out of backups from now on too.
    static func make(_ folder: URL) throws {
        let there = FileManager.default.fileExists(atPath: folder.path)
        if !there { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        // Nothing is lost for want of a mark on a folder that is in use.
        do { try keepOut(folder) } catch { if !there { throw error } }
    }

    /// What is in the folder is in no iPhone backup; new files in it can be read and written once the phone was unlocked.
    private static func keepOut(_ folder: URL) throws {
        var folder = folder, values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
        #if os(iOS)
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: folder.path)
        #endif
    }

    /// Every folder with something private in it.
    static let names = ["glasses-audio", "unsent-sentences", "meeting-pieces", "meetings", "Scripts", "heard", "marked", "ahead", "trip", DayTitles.name]

    /// As Lens starts: older builds made some of these without the mark, and what uses them may not run today.
    static func keepAllOut(in base: URL = KeptFolder.base) {
        for name in names {
            let folder = base.appendingPathComponent(name, isDirectory: true)
            if FileManager.default.fileExists(atPath: folder.path) { try? keepOut(folder) }
        }
    }
}
