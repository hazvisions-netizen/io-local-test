import Foundation

/// What the wearer has set for Lens without a relay, and the AI that comes of it. The keys are in the `KeyStore` and nowhere else.
final class PhoneSetup: @unchecked Sendable {
    struct Kept: Codable, Sendable, Equatable {
        /// Whether the wearer's own account at a provider is asked. Without it only the model on the phone is, and nothing is sent anywhere.
        var account = false
        var ai = AISettings()
        var cards = false
        var terms: [String]?
        /// The text of all that is heard is kept on this phone too, not only of what the glasses held while it was away.
        var keepsText: Bool?
        /// The text of a day may go to the account once, to be written up for the briefing, the evening summary and what goes with them.
        var usesWords: Bool?
        /// What the wearer speaks.
        var language = "en-US"

        /// The line to keep of a sentence that was heard as it was said, or nil when it is let go. Who answers has no part in it.
        func line(_ made: JSONValue, at: Date, sound: MediaLine? = nil, own: Bool? = nil) -> KeptText.Line? {
            guard keepsText == true, let heard = made["heard"]?.string, !heard.isEmpty else { return nil }
            return .init(at: at, text: heard, heard: sound, own: own)
        }
    }

    static let key = "onPhoneSetup"

    let meter: UsageMeter
    let keys: any KeyStore
    let phone: (any OnPhoneModel)?
    private let defaults: UserDefaults
    private let transport: URLSessionConfiguration
    private let lock = NSLock()
    private var now: Kept
    /// Kept as long as the settings are the same: it remembers what its models turned out not to do.
    private var made: (ai: AISettings, client: ProviderClient)?

    init(defaults: UserDefaults = .standard, keys: any KeyStore = KeychainKeyStore(), meter: UsageMeter, phone: (any OnPhoneModel)?, transport: URLSessionConfiguration = AITransport.plain) {
        (self.defaults, self.keys, self.meter, self.phone, self.transport) = (defaults, keys, meter, phone, transport)
        now = defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode(Kept.self, from: $0) } ?? Kept()
    }

    var kept: Kept {
        get { lock.withLock { now } }
        set {
            lock.withLock {
                now = newValue
                defaults.set(try? JSONEncoder().encode(newValue), forKey: Self.key)
            }
        }
    }

    /// Takes from a page's copy who answers, and what goes with that. The rest is set in other places too, and an old copy must
    /// not put it back: choosing Apple's model switched the keeping of text off that had been switched on in the Memory tab.
    func answer(as page: Kept) {
        lock.withLock {
            (now.account, now.ai, now.cards, now.language) = (page.account, page.ai, page.cards, page.language)
            defaults.set(try? JSONEncoder().encode(now), forKey: Self.key)
        }
    }

    /// Whether there is a key for these settings. One that cannot be read just now, before the phone is first unlocked, is there.
    func hasKey(_ ai: AISettings) -> Bool {
        do { return try keys.key(ai.keyName) != nil } catch { return true }
    }

    /// The account is set up well enough to be asked.
    var usesAccount: Bool {
        let kept = kept
        return kept.account && kept.ai.problem == nil && (kept.ai.provider == .compatible || hasKey(kept.ai))
    }

    func client(_ ai: AISettings) -> ProviderClient {
        lock.withLock {
            if let made, made.ai == ai { return made.client }
            let client = ProviderClient(ai, keys: keys, meter: meter, transport: transport)
            made = (ai, client)
            return client
        }
    }

    func ai() -> PhoneFirst { PhoneFirst(phone: phone, account: usesAccount ? client(kept.ai) : nil) }

    /// What it is called: Claude only where Claude answers.
    var name: String { usesAccount && kept.ai.provider == .anthropic ? "Claude" : "Assistant" }

    /// Whether anything can answer at all.
    var answers: Bool { usesAccount || (phone != nil && phone?.missing == nil) }

    /// Where text goes, for the pages that ask before listening and in Settings.
    var goes: String {
        guard usesAccount else {
            return answers ? "Nowhere: Apple's model on this iPhone answers." : "Nowhere yet: nothing is set up that could answer."
        }
        return switch kept.ai.provider {
        case .anthropic: "To Claude, from Anthropic, with your own key."
        case .openai: "To OpenAI, with your own key."
        case .gemini: "To Gemini, from Google, with your own key."
        case .compatible: "To your own AI server, \(URL(string: kept.ai.base)?.host() ?? "")."
        }
    }

    /// The settings as `PhoneMind` wants them. `phrase` is the one typed, or nil for the usual one.
    func mind(phrase: String?) -> PhoneMind.Settings {
        let kept = kept
        return .init(name: name, phrase: phrase ?? "Hey \(name)", cards: kept.cards && usesAccount, terms: kept.terms ?? [], language: kept.language)
    }
}
