import Foundation

/// An alarm set in Lens or by voice. The glasses are given its time and days and ring it by
/// themselves, with the phone away too; its name stays here.
struct WakeAlarm: Codable, Identifiable, Sendable, Equatable {
    var id = UUID()
    var on = true
    /// Minutes after midnight, wherever the wearer is.
    var minute: Int
    /// The days it rings each week: bit 0 Monday to bit 6 Sunday. 0: once, on `day`.
    var days = 0
    /// Days since 1 January 1970, for one that rings once.
    var day = 0
    var name = ""

    static let most = 4
    static let snooze: TimeInterval = 540
    /// How long after its time an alarm can still be stopped or put off: four rings nobody
    /// answers, nine minutes apart, or glasses that held it while they were folded.
    static let underWay: TimeInterval = 2400

    // MARK: Days

    /// The day `date` is on, in the glasses' count.
    static func day(of date: Date, calendar: Calendar) -> Int {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return Int(((utc.date(from: parts) ?? date).timeIntervalSince1970 / 86400).rounded(.down))
    }

    /// A day as the desktop writes it, "2026-12-30".
    static func day(_ text: String) -> Int? {
        let parts = text.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3, let date = utc.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2])) else { return nil }
        return Int(date.timeIntervalSince1970 / 86400)
    }

    private static var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "GMT") ?? .current
        return calendar
    }

    /// Its time on that day, where the wearer is.
    private func moment(on day: Int, calendar: Calendar) -> Date? {
        var parts = Self.utc.dateComponents([.year, .month, .day], from: Date(timeIntervalSince1970: Double(day) * 86400))
        parts.hour = minute / 60
        parts.minute = minute % 60
        return calendar.date(from: parts)
    }

    private func rings(on day: Int) -> Bool {
        // The first of January 1970 was a Thursday.
        days == 0 ? day == self.day : days >> ((day + 3) % 7) & 1 == 1
    }

    /// When it next rings; nil for one that is off or has rung.
    func next(after now: Date, calendar: Calendar) -> Date? {
        guard on else { return nil }
        let today = Self.day(of: now, calendar: calendar)
        for day in days == 0 ? self.day...self.day : today...today + 8 where rings(on: day) {
            if let time = moment(on: day, calendar: calendar), time > now { return time }
        }
        return nil
    }

    /// When it last rang, or was to.
    func last(before now: Date, calendar: Calendar) -> Date? {
        guard on else { return nil }
        let today = Self.day(of: now, calendar: calendar)
        for day in (days == 0 ? self.day...self.day : today - 8...today).reversed() where rings(on: day) {
            if let time = moment(on: day, calendar: calendar), time <= now { return time }
        }
        return nil
    }

    /// Set for the next time the clocks show it, once.
    mutating func setNext(after now: Date, calendar: Calendar) {
        on = true
        guard days == 0 else { return }
        day = Self.day(of: now, calendar: calendar)
        if next(after: now, calendar: calendar) == nil { day += 1 }
    }

    // MARK: In words

    static func said(minute: Int) -> String {
        String(format: "%d:%02d %@", (minute / 60 + 11) % 12 + 1, minute % 60, minute < 720 ? "AM" : "PM")
    }

    static let dayNames = ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"]

    static func said(days: Int) -> String {
        switch days {
        case 0: "Once"
        case 127: "Every day"
        case 31: "Weekdays"
        case 96: "Weekends"
        default: dayNames.indices.filter { days >> $0 & 1 == 1 }.map { dayNames[$0] }.joined(separator: ", ")
        }
    }

    /// "Today", "Tomorrow", "Wed" or "Every day": when it rings.
    func when(now: Date, calendar: Calendar) -> String {
        if days != 0 { return Self.said(days: days) }
        guard next(after: now, calendar: calendar) != nil else { return on ? "Has rung" : "Once" }
        let ahead = day - Self.day(of: now, calendar: calendar)
        return ahead == 0 ? "Today" : ahead == 1 ? "Tomorrow" : Self.dayNames[(day + 3) % 7]
    }
}

/// What someone asked for out loud, as `alarmSaid` in `shared/prompts/rules.mjs` read it.
struct WakeAlarmSaid: Codable, Sendable, Equatable {
    var minute: Int?
    var days: Int?
    var date: String?
    var label: String?
    var cancel: Bool?
    var all: Bool?
    var minutes: [Int]?
    var snooze: Bool?
}

/// The four alarms. Each keeps its place, by which the glasses know it: taking one away does not
/// move another, which may be ringing.
struct WakeAlarmList: Codable, Sendable, Equatable {
    private(set) var places: [WakeAlarm?] = Array(repeating: nil, count: WakeAlarm.most)

    var all: [WakeAlarm] { places.compactMap { $0 } }
    /// As the page shows them: by the time of day.
    var sorted: [WakeAlarm] { all.sorted { ($0.minute, $0.id.uuidString) < ($1.minute, $1.id.uuidString) } }
    func at(_ place: Int) -> WakeAlarm? { places.indices.contains(place) ? places[place] : nil }

    /// The next to ring, and when.
    func next(after now: Date, calendar: Calendar) -> (alarm: WakeAlarm, time: Date)? {
        all.compactMap { alarm in alarm.next(after: now, calendar: calendar).map { (alarm: alarm, time: $0) } }.min { $0.time < $1.time }
    }

    /// Put in, or changed. False when all four are in use.
    mutating func put(_ alarm: WakeAlarm, now: Date, calendar: Calendar) -> Bool {
        if let place = places.firstIndex(where: { $0?.id == alarm.id }) {
            places[place] = alarm
            return true
        }
        // A free place, or that of one that rang and will not again.
        guard let place = places.firstIndex(where: { $0 == nil })
            ?? places.firstIndex(where: { $0.map { $0.on && $0.days == 0 && $0.last(before: now.addingTimeInterval(-WakeAlarm.underWay), calendar: calendar) != nil } ?? false })
        else { return false }
        places[place] = alarm
        return true
    }

    mutating func remove(_ id: UUID) {
        for place in places.indices where places[place]?.id == id { places[place] = nil }
    }

    /// Those the glasses had when Lens has none of its own, as after it was installed again.
    mutating func adopt(_ told: WakeAlarmsTold) {
        for place in places.indices where told.alarms[place].on {
            places[place] = WakeAlarm(minute: told.alarms[place].minute, days: told.alarms[place].days, day: told.alarms[place].day)
        }
    }

    // MARK: Asked for out loud

    enum Outcome: Sendable, Equatable {
        /// Done, or to be done with the one that rings.
        case changed, stop, snooze
        /// Nothing was changed, and why.
        case no(String)
    }

    /// `underWay`: an alarm rings or is put off now.
    mutating func take(_ said: WakeAlarmSaid, underWay: Bool, now: Date, calendar: Calendar) -> Outcome {
        if said.snooze == true { return underWay ? .snooze : .no("No alarm is ringing.") }
        let label = (said.label ?? "").trimmingCharacters(in: .whitespaces)
        if said.cancel == true {
            let minutes = said.minutes ?? []
            // "Stop the alarm" while it rings is about that one ring.
            if underWay, said.all != true, minutes.isEmpty, label.isEmpty { return .stop }
            var wanted = all.filter { $0.next(after: now, calendar: calendar) != nil }
            // It rings, and will not again: that ring is all there is to cancel.
            if wanted.isEmpty { return underWay ? .stop : .no("No alarm is set.") }
            if said.all != true {
                if !minutes.isEmpty { wanted = wanted.filter { minutes.contains($0.minute) } }
                if !label.isEmpty { wanted = wanted.filter { $0.name.localizedCaseInsensitiveContains(label) } }
                if wanted.isEmpty { return .no("No such alarm is set.") }
                if wanted.count > 1 { return .no("Which alarm? Say its time.") }
            }
            for alarm in wanted {
                // One for days of the week is only switched off, so that it can be switched on again.
                if alarm.days == 0 { remove(alarm.id) } else {
                    var off = alarm
                    off.on = false
                    _ = put(off, now: now, calendar: calendar)
                }
            }
            return .changed
        }
        guard let minute = said.minute, (0..<1440).contains(minute) else { return .no("Lens did not understand the time.") }
        var alarm = WakeAlarm(minute: minute, days: (said.days ?? 0) & 127, name: label)
        if alarm.days == 0 {
            guard let day = said.date.flatMap({ WakeAlarm.day($0) }) else { return .no("Lens did not understand the day.") }
            alarm.day = day
            // Its minute went by while the words were on their way.
            if alarm.next(after: now, calendar: calendar) == nil { return .no("That time has just passed.") }
        }
        // The same one again is that one, switched on.
        if var same = all.first(where: { $0.minute == alarm.minute && $0.days == alarm.days && ($0.days != 0 || $0.day == alarm.day) }) {
            same.on = true
            if !label.isEmpty { same.name = label }
            alarm = same
        }
        return put(alarm, now: now, calendar: calendar) ? .changed : .no("All four alarms are in use. Take one away in Lens first.")
    }

    // MARK: The phone's own ringing

    /// One notification: at the next time that fits the parts, and each time after when it repeats.
    struct Ring: Sendable, Equatable {
        var id: String
        var parts: DateComponents
        var repeats: Bool
        var alarm: WakeAlarm
    }

    static let prefix = "alarm-"

    func rings(now: Date, calendar: Calendar) -> [Ring] {
        all.flatMap { alarm -> [Ring] in
            guard let next = alarm.next(after: now, calendar: calendar) else { return [] }
            let id = Self.prefix + alarm.id.uuidString
            let time = DateComponents(hour: alarm.minute / 60, minute: alarm.minute % 60)
            if alarm.days == 0 {
                return [Ring(id: id, parts: calendar.dateComponents([.year, .month, .day, .hour, .minute], from: next), repeats: false, alarm: alarm)]
            }
            if alarm.days == 127 { return [Ring(id: id, parts: time, repeats: true, alarm: alarm)] }
            return (0..<7).filter { alarm.days >> $0 & 1 == 1 }.map { day in
                var parts = time
                // Foundation counts Sunday as 1.
                parts.weekday = (day + 1) % 7 + 1
                return Ring(id: "\(id)-\(day)", parts: parts, repeats: true, alarm: alarm)
            }
        }
    }

    /// Whether what the glasses still ring, hold or have put off was stopped on the phone while they were away.
    func stoppedHere(_ told: WakeAlarmsTold, stopped: Date?, now: Date, calendar: Calendar) -> Bool {
        guard told.underWay, let stopped, now.timeIntervalSince(stopped) < WakeAlarm.underWay else { return false }
        return (told.ringing + told.snoozed).allSatisfy { place in
            at(place)?.last(before: now, calendar: calendar).map { $0 <= stopped } ?? false
        }
    }

    /// The alarms whose time went by at most `WakeAlarm.underWay` ago and that were not stopped since.
    func underWay(now: Date, stopped: Date?, calendar: Calendar) -> [WakeAlarm] {
        all.filter { alarm in
            guard let last = alarm.last(before: now, calendar: calendar) else { return false }
            return now.timeIntervalSince(last) < WakeAlarm.underWay && stopped.map { $0 < last } ?? true
        }
    }
}

/// How the alarms stand on the glasses.
struct WakeAlarmsTold: Sendable, Equatable {
    /// One as the glasses keep it: no name.
    struct Kept: Sendable, Equatable {
        var on = false
        var days = 0
        var minute = 0
        var day = 0
    }

    var alarms: [Kept]
    /// They know the time. Without it nothing rings.
    var clock: Bool
    /// They are on the storage chip and outlast a restart.
    var saved: Bool
    /// The places of those that ring, and of those put off.
    var ringing: [Int]
    var snoozed: [Int]
    /// The place of the one nobody answered, and the minute it was for.
    var missed: Int?
    var missedMinute = 0

    /// Something to stop.
    var underWay: Bool { !ringing.isEmpty || !snoozed.isEmpty }

    // MARK: On the link (`io-local-protocol/src/alarms.rs`)

    enum Ask: Sendable, Equatable {
        case state, set(WakeAlarmList), stop, snooze
        /// The missed one was seen here.
        case seen
    }

    static let tag: UInt8 = 0x09
    private static let revision: UInt8 = 1

    static func kept(_ list: WakeAlarmList) -> [Kept] {
        list.places.map { alarm in
            alarm.map { Kept(on: $0.on, days: $0.days & 127, minute: min(1439, max(0, $0.minute)), day: $0.days == 0 ? min(65535, max(0, $0.day)) : 0) } ?? Kept()
        }
    }

    static func message(_ ask: Ask, tag: UInt8 = tag) -> Data {
        var data = Data([1, tag, revision])
        switch ask {
        case .state: data.append(0)
        case .stop: data.append(3)
        case .snooze: data.append(4)
        case .seen: data.append(5)
        case .set(let list):
            data.append(1)
            for alarm in kept(list) {
                data.append(contentsOf: [UInt8(alarm.on ? 1 : 0), UInt8(alarm.days)])
                for word in [alarm.minute, alarm.day] { data.append(contentsOf: [UInt8(word & 0xFF), UInt8(word >> 8)]) }
            }
        }
        return data
    }

    /// Read what the glasses say. `nil` if it is about something else.
    init?(_ payload: Data) {
        let bytes = [UInt8](payload)
        guard bytes.count >= 34, bytes[0] == 1, bytes[1] == Self.tag, bytes[2] >= 1, bytes[3] == 2 else { return nil }
        let word = { (at: Int) in Int(bytes[at]) | Int(bytes[at + 1]) << 8 }
        alarms = (0..<WakeAlarm.most).map { place in
            let at = 4 + 6 * place
            return Kept(on: bytes[at] == 1, days: Int(bytes[at + 1]), minute: word(at + 2), day: word(at + 4))
        }
        clock = bytes[28] & 1 != 0
        saved = bytes[28] & 2 != 0
        ringing = (0..<WakeAlarm.most).filter { bytes[29] >> $0 & 1 == 1 }
        snoozed = (0..<WakeAlarm.most).filter { bytes[30] >> $0 & 1 == 1 }
        missed = bytes[31] < WakeAlarm.most ? Int(bytes[31]) : nil
        missedMinute = word(32)
    }
}

/// The time as the glasses keep it: UTC, how far the clocks here are from that, and when and to
/// what that next changes, so that summer time begins with the phone away.
enum GlassesTime {
    static let tag: UInt8 = 0x08

    static func message(_ date: Date, zone: TimeZone) -> Data {
        let time = date.timeIntervalSince1970
        let utc = UInt32(clamping: Int(time.rounded(.down)))
        let ms = UInt16(clamping: Int((time - time.rounded(.down)) * 1000))
        let minutes = { (at: Date) in Int16(clamping: zone.secondsFromGMT(for: at) / 60) }
        let now = minutes(date)
        var change: UInt32 = 0
        var after = now
        if let next = zone.nextDaylightSavingTimeTransition(after: date), minutes(next.addingTimeInterval(1)) != now {
            change = UInt32(clamping: Int(next.timeIntervalSince1970))
            after = minutes(next.addingTimeInterval(1))
        }
        var data = Data([1, tag])
        func add(_ value: some FixedWidthInteger) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        add(utc)
        add(ms)
        add(now)
        add(change)
        add(after)
        return data
    }
}
