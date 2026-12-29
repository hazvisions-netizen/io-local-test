import Foundation
import JavaScriptCore

/// One hosted app, running: its own JavaScript engine on its own queue, with nothing to reach
/// but the calls of `HostedPrelude`. It has no network, no microphone, no files, no contacts, no
/// photos and no location, because nothing hands it any; the calendar and named hosts are there
/// only when the owner gave them.
///
/// It is held to a time for each call, a share of the processor over half a minute, and an
/// amount of memory, and is ended when it goes over. For the first of these the engine must
/// be able to break off a script that never returns. Apple has a call for that which is not in
/// the public headers, so it is looked up as Lens runs; where it is missing no app is started.
/// The engine asks between steps of the script, so one long step inside the engine itself (a
/// search through a huge text) is not broken off. A second watch, from outside, sees that: the app
/// is given up, and no other is started until that step has come to its end or Lens is restarted.
final class HostedSandbox: @unchecked Sendable {
    enum Event: Sendable, Equatable {
        case frame(Data)
        case log(String)
        /// It is over, and why, in words to show; `nil` when the app or Lens closed it.
        case ended(String?)
    }

    /// One entry of the calendar as an app gets it.
    struct Entry: Codable, Sendable, Equatable {
        var title: String
        /// Milliseconds since 1970, as JavaScript counts.
        var start: Double
        var end: Double
    }

    struct Grants: Sendable {
        /// Hosts the owner has approved for this app.
        var hosts: Set<String> = []
        /// The next entries, soonest first; absent when the app may not see the calendar.
        var calendar: (@Sendable (Int) -> [Entry])?
    }

    /// The longest an app may work at one go, and while it starts.
    static let callSeconds = 0.25
    static let startSeconds = 0.5
    /// The most of the processor's time an app may use in any half minute.
    static let shareSeconds = 2.0
    static let shareWindow = 30.0
    static let leastTimer = 0.1
    static let mostTimers = 16
    static let logLinesAMinute = 20

    private let package: HostedPackage
    private let grants: Grants
    private let report: @Sendable (Event) -> Void
    private let queue: DispatchQueue
    private let leash = HostedLeash()
    private let network: HostedFetch?

    /// How long one call may be stuck inside the engine before the app is given up.
    static let stuckSeconds = 4.0
    private static let watch = DispatchQueue(label: "hosted app watch")
    /// Scripts given up and still going. Touched on `watch` only, as are the three below.
    nonisolated(unsafe) private static var stuck = 0
    private var call = 0
    private var working = false
    private var givenUp = false

    // All below is touched on `queue` only.
    private var context: JSContext?
    private var host: JSValue?
    private var ended = false
    private var paused = false
    private var trouble: String?
    private var closing = false
    /// Names the app looked for in `rapp` that are not there.
    private var missing: [String] = []
    private var spent: [(at: Double, cpu: Double)] = []
    private var timers: [Int: (wait: Double, work: DispatchWorkItem?)] = [:]
    private var logged: (minute: Int, lines: Int) = (0, 0)

    /// `classes` stands in for the network in tests.
    init(_ package: HostedPackage, grants: Grants = Grants(), classes: [AnyClass]? = nil, report: @escaping @Sendable (Event) -> Void) {
        (self.package, self.grants, self.report) = (package, grants, report)
        queue = DispatchQueue(label: "hosted app", qos: .utility)
        // Approved and in the manifest: with nothing in both there is no `fetch` at all.
        let hosts = Set(package.hosts).intersection(grants.hosts)
        let id = package.id
        network = hosts.isEmpty ? nil : HostedFetch(app: id, manifest: Set(package.hosts), approved: hosts, classes: classes) { report(.log($0)) }
    }

    static var canStopRunaways: Bool { HostedLeash.available }

    func start() { queue.async { self.begin() } }
    func turn(_ steps: Int) { queue.async { self.run { $0.invokeMethod("turn", withArguments: [steps]) } } }
    func press() { queue.async { self.run { $0.invokeMethod("press", withArguments: []) } } }

    /// Off the display: its timers stand still until it is back, so it uses nothing.
    func pause() {
        queue.async {
            guard !self.paused, !self.ended else { return }
            self.run { $0.invokeMethod("pause", withArguments: []) }
            self.paused = true
            for id in self.timers.keys { self.timers[id]?.work?.cancel() }
        }
    }

    func resume() {
        queue.async {
            guard self.paused, !self.ended else { return }
            self.paused = false
            for (id, timer) in self.timers { self.arm(id, timer.wait) }
            self.run { $0.invokeMethod("resume", withArguments: []) }
        }
    }

    func stop() {
        queue.async {
            self.run { $0.invokeMethod("stop", withArguments: []) }
            self.end(nil)
        }
    }

    // MARK: On the queue

    private func begin() {
        guard !ended, context == nil else { return }
        guard HostedLeash.available, let machine = JSVirtualMachine(), let context = JSContext(virtualMachine: machine) else {
            return end("This iOS gives Lens no way to stop an app that hangs, so apps are not run.")
        }
        guard Self.watch.sync(execute: { Self.stuck == 0 }) else {
            return end("An app that was given up is still busy. Close Lens and open it again to run apps.")
        }
        self.context = context
        leash.hold(context)
        context.exceptionHandler = { [weak self] _, error in
            guard let self, trouble == nil else { return }
            let words = error?.toString() ?? "unknown error"
            let line = error?.objectForKeyedSubscript("line")?.toInt32() ?? 0
            trouble = (words.hasSuffix(".") ? String(words.prefix(200).dropLast()) : String(words.prefix(200))) + (line > 0 ? " (line \(line))" : "")
        }
        let meta: [String: Any] = [
            "id": package.id, "name": package.name, "version": package.version,
            "network": network != nil, "calendar": grants.calendar != nil,
        ]
        let native: @convention(block) (String, String, Double) -> String = { [weak self] kind, text, number in
            self?.answer(kind, text, number) ?? "!The app is over."
        }
        guard let prelude = context.evaluateScript(HostedPrelude.source, withSourceURL: URL(string: "lens")),
              let host = prelude.call(withArguments: [JSValue(object: native, in: context) as Any, meta]), host.isObject else {
            return end("Lens could not set the app up: \(trouble ?? "unknown error").")
        }
        self.host = host
        run(limit: Self.startSeconds) { [package] _ in
            _ = context.evaluateScript(package.script, withSourceURL: URL(string: "main.js"))
        }
    }

    /// Let the app work, on its leash, and see to what came of it.
    private func run(limit: Double = HostedSandbox.callSeconds, _ work: (JSValue) -> Void) {
        guard !ended, let host else { return }
        trouble = nil
        setOff()
        leash.begin(limit)
        work(host)
        let (cpu, cut) = leash.end()
        guard cameBack() else { return end(nil) }
        if let cut { return end(cut) }
        if let trouble {
            let parts = missing.isEmpty ? "" : " It uses parts of rapp that Lens does not have: \(missing.prefix(6).joined(separator: ", "))\(missing.count > 6 ? " and more" : "")."
            return end("The app failed: \(trouble).\(parts)")
        }
        if closing { return end(nil) }
        let now = ProcessInfo.processInfo.systemUptime
        spent.append((now, cpu))
        spent.removeAll { $0.at < now - Self.shareWindow }
        if spent.reduce(0, { $0 + $1.cpu }) > Self.shareSeconds { return end("The app was stopped: it kept the phone too busy.") }
        if leash.grown() { return end("The app was stopped: it took too much memory.") }
    }

    /// Watch this call from outside. Half seconds are counted, not the clock, so that Lens being
    /// put to sleep in the middle of a call does not count against the app.
    private func setOff() {
        Self.watch.async { [self] in
            call += 1
            working = true
            look(call, left: Int(Self.stuckSeconds * 2))
        }
    }

    private func look(_ mine: Int, left: Int) {
        Self.watch.asyncAfter(deadline: .now() + 0.5) { [self] in
            guard working, call == mine else { return }
            guard left <= 1 else { return look(mine, left: left - 1) }
            givenUp = true
            Self.stuck += 1
            report(.ended("The app was given up: it hangs where Lens cannot stop it. Close Lens and open it again."))
        }
    }

    /// Whether the call came back before the app was given up.
    private func cameBack() -> Bool {
        Self.watch.sync {
            working = false
            if givenUp { Self.stuck -= 1 }
            return !givenUp
        }
    }

    private func end(_ why: String?) {
        guard !ended else { return }
        ended = true
        for timer in timers.values { timer.work?.cancel() }
        timers = [:]
        network?.close()
        host = nil
        context?.exceptionHandler = nil
        context = nil
        // One that was given up has been reported.
        if !Self.watch.sync(execute: { givenUp }) { report(.ended(why)) }
    }

    // MARK: What an app may ask for

    /// "!" and words for a refusal, which the prelude throws in the app; else the answer.
    private func answer(_ kind: String, _ text: String, _ number: Double) -> String {
        guard !ended else { return "!The app is over." }
        switch kind {
        case "draw":
            do {
                report(.frame(try Self.picture(text)))
                return ""
            } catch let problem as HostedCanvas.Problem {
                return "!Not drawn: \(problem.words)."
            } catch { return "!Not drawn." }
        case "log":
            let minute = Int(ProcessInfo.processInfo.systemUptime / 60)
            logged = logged.minute == minute ? (minute, logged.lines + 1) : (minute, 1)
            if logged.lines <= Self.logLinesAMinute { report(.log("app \(package.id): \(GlassesWire.text(text, bytes: 300))")) }
            return ""
        case "timer":
            guard let id = Int(text), timers[id] != nil || timers.count < Self.mostTimers else { return "!Too many timers." }
            let wait = number.isFinite ? min(max(number / 1000, Self.leastTimer), 86400) : 86400
            arm(id, wait)
            return ""
        case "cancel":
            if let id = Int(text) { timers.removeValue(forKey: id)?.work?.cancel() }
            return ""
        case "measure": return "\(HostedText.width(String(text.prefix(1000)), size: number))"
        case "wrap": return Self.wrapped(text) ?? "!That text cannot be set."
        case "calendar":
            guard let calendar = grants.calendar else { return "!The app may not see the calendar." }
            let entries = calendar(min(max(number.isFinite ? Int(number) : 1, 1), 10))
            return (try? JSONEncoder().encode(entries)).map { String(decoding: $0, as: UTF8.self) } ?? "[]"
        case "fetch": return request(text)
        case "close":
            closing = true
            return ""
        case "missing":
            if missing.count < 200, !missing.contains(text) { missing.append(GlassesWire.text(text, bytes: 40)) }
            return ""
        case "crash":
            trouble = trouble ?? String(text.prefix(200))
            return ""
        default: return "!Lens has no such call."
        }
    }

    private func arm(_ id: Int, _ wait: Double) {
        timers[id]?.work?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !paused, !ended, timers[id] != nil else { return }
            timers[id] = nil
            run { $0.invokeMethod("fire", withArguments: [id]) }
        }
        timers[id] = (wait, paused ? nil : work)
        if !paused { queue.asyncAfter(deadline: .now() + wait, execute: work) }
    }

    private struct Ask: Decodable {
        var id: Int, url: String, method: String, headers: [String: String], body: String?
    }

    private func request(_ text: String) -> String {
        guard let network else { return "!The app has no host it may reach." }
        guard let ask = try? JSONDecoder().decode(Ask.self, from: Data(text.utf8)) else { return "!That request cannot be read." }
        let request = HostedFetch.Request(url: ask.url, method: ask.method, headers: ask.headers, body: ask.body.map { Data($0.utf8) })
        Task { [weak self] in
            var reply: [String: Any]
            do {
                let answer = try await network.fetch(request)
                reply = ["status": answer.status, "headers": answer.headers, "body": String(decoding: answer.body, as: UTF8.self)]
            } catch let refusal as HostedNet.Refusal {
                reply = ["error": "Refused: \(refusal.words)."]
            } catch let problem as HostedCanvas.Problem {
                reply = ["error": "Refused: \(problem.words)."]
            } catch {
                reply = ["error": "The request failed: \(error.localizedDescription)"]
            }
            let json = (try? JSONSerialization.data(withJSONObject: reply)).map { String(decoding: $0, as: UTF8.self) } ?? "{\"error\":\"The answer cannot be read.\"}"
            guard let self else { return }
            queue.async { self.run { $0.invokeMethod("settle", withArguments: [ask.id, json]) } }
        }
        return ""
    }

    private struct Wrap: Decodable { var text: String, width: Double, size: Double, lines: Int }

    private static func wrapped(_ text: String) -> String? {
        guard let ask = try? JSONDecoder().decode(Wrap.self, from: Data(text.utf8)), ask.width.isFinite else { return nil }
        let lines = HostedText.wrap(String(ask.text.prefix(2000)), size: ask.size, width: ask.width, lines: min(max(ask.lines, 0), 20))
        return (try? JSONEncoder().encode(lines)).map { String(decoding: $0, as: UTF8.self) }
    }

    /// The commands of `iolocal.draw`, as the prelude lists them, as a screen for the glasses.
    static func picture(_ json: String) throws -> Data {
        guard json.utf8.count <= 256 * 1024, let ops = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [[Any]] else {
            throw HostedCanvas.Problem(words: "the drawing cannot be read")
        }
        var canvas = HostedCanvas()
        for op in ops {
            func number(_ at: Int, _ otherwise: Double? = nil) throws -> Double {
                if op.indices.contains(at), let value = op[at] as? NSNumber { return value.doubleValue }
                guard let otherwise, !op.indices.contains(at) || op[at] is NSNull else {
                    throw HostedCanvas.Problem(words: "\(op.first ?? "a command") needs a number")
                }
                return otherwise
            }
            func string(_ at: Int) -> String { op.indices.contains(at) ? op[at] as? String ?? "" : "" }
            func tone(_ at: Int, _ otherwise: HostedCanvas.Tone = .text) throws -> HostedCanvas.Tone {
                switch string(at) {
                case "": otherwise
                case "trace": .trace
                case "quiet": .quiet
                case "text": .text
                case "peak": .peak
                default: throw HostedCanvas.Problem(words: "a tone is trace, quiet, text or peak")
                }
            }
            func align(_ at: Int) throws -> HostedCanvas.Align {
                switch string(at) {
                case "", "left": .left
                case "center": .center
                case "right": .right
                default: throw HostedCanvas.Problem(words: "align is left, center or right")
                }
            }
            switch op.first as? String {
            case "text": try canvas.text(string(1), x: number(2), y: number(3), size: number(4, 19), align: align(5), tone: tone(6))
            case "number": try canvas.number(string(1), x: number(2), y: number(3), height: number(4, 64), align: align(5), tone: tone(6, .peak))
            case "line": try canvas.line(number(1), number(2), number(3), number(4), width: number(5, 2), tone: tone(6))
            case "rect": try canvas.rect(number(1), number(2), number(3), number(4), radius: number(5, 0), width: number(6, 2), tone: tone(7))
            case "arc": try canvas.arc(number(1), number(2), number(3), start: number(4), sweep: number(5), width: number(6, 2), tone: tone(7))
            case "dot": try canvas.dot(number(1), number(2), number(3), tone: tone(4))
            case "icon": try canvas.icon(string(1), number(2), number(3), size: number(4, 40), tone: tone(5))
            case "bitmap":
                let pixels = (op.indices.contains(1) ? op[1] as? [NSNumber] : nil) ?? []
                let side = 1.0...Double(HostedCanvas.maxPicture)
                guard try side.contains(number(4)), try side.contains(number(5)) else { throw HostedCanvas.Problem(words: "a picture is at most 64 by 64") }
                try canvas.bitmap(x: number(2), y: number(3), w: Int(number(4)), h: Int(number(5)), bits: number(6, 1) == 2 ? 2 : 1, tone: tone(7, .peak),
                                  pixels: pixels.map { UInt8(clamping: $0.intValue) })
            case "clip": try canvas.clip((number(1), number(2), number(3), number(4)))
            case "unclip": try canvas.clip(nil)
            case "brackets": try canvas.brackets(number(1), number(2), number(3), number(4), tone: tone(5, .peak))
            default: throw HostedCanvas.Problem(words: "there is no such drawing command")
            }
        }
        return canvas.data
    }
}

/// Keeps count of the time and memory an app takes while it works, and breaks it off.
final class HostedLeash: @unchecked Sendable {
    private typealias ShouldEnd = @convention(c) (JSContextRef?, UnsafeMutableRawPointer?) -> Bool
    private typealias SetLimit = @convention(c) (JSContextGroupRef?, Double, ShouldEnd?, UnsafeMutableRawPointer?) -> Void

    private static let setLimit: SetLimit? = {
        guard let found = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "JSContextGroupSetExecutionTimeLimit") else { return nil }
        return unsafeBitCast(found, to: SetLimit.self)
    }()

    static var available: Bool { setLimit != nil }

    /// How often the engine asks whether to go on.
    private static let slice = 0.02
    /// Memory Lens may grow by while an app works at one go, and over all of its life.
    private static let burstBytes: UInt64 = 64 << 20
    private static let lifeBytes: UInt64 = 150 << 20

    private var limit = 0.0
    private var from = 0.0
    private var bytesFrom: UInt64 = 0
    private let bytesAtBirth = HostedLeash.footprint()
    private var cut: String?

    func hold(_ context: JSContext) {
        arm(context.jsGlobalContextRef)
    }

    /// The engine asks once for each time this is set, so it is set again with every answer.
    private func arm(_ context: JSContextRef?) {
        Self.setLimit?(JSContextGetGroup(context), Self.slice, { context, held in
            guard let held else { return true }
            let leash = Unmanaged<HostedLeash>.fromOpaque(held).takeUnretainedValue()
            if leash.over() { return true }
            leash.arm(context)
            return false
        }, Unmanaged.passUnretained(self).toOpaque())
    }

    func begin(_ limit: Double) {
        (self.limit, from, bytesFrom, cut) = (limit, Self.cpu(), Self.footprint(), nil)
    }

    /// The time taken, and why it was broken off if it was.
    func end() -> (cpu: Double, cut: String?) {
        let cpu = Self.cpu() - from
        // One that slipped back just before it was asked is over all the same.
        if cut == nil, cpu > limit * 2 { cut = Self.tooLong }
        return (cpu, cut)
    }

    func grown() -> Bool { Self.footprint() > bytesAtBirth + Self.lifeBytes }

    private static let tooLong = "The app was stopped: it did not come to an end."

    private func over() -> Bool {
        if Self.footprint() > bytesFrom + Self.burstBytes { cut = "The app was stopped: it took too much memory." }
        if Self.cpu() - from >= limit { cut = Self.tooLong }
        return cut != nil
    }

    /// Processor time of this thread, in seconds.
    private static func cpu() -> Double { Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1e9 }

    private static func footprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let done = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return done == KERN_SUCCESS ? info.phys_footprint : 0
    }
}
