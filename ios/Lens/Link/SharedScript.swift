import Foundation

/// Words shared to Lens from another app that are something to read aloud and not a place, and the
/// `lens://script` link that carries them in. The share extension holds this file too.
struct SharedScript: Equatable {
    /// More than the glasses take, so that Lens can say by how much it is too long.
    static let mostLetters = 40_000
    var text: String

    /// A place has a few short lines: longer than that is a script. A link to a map never is one.
    static func read(url: URL?, text: String?) -> SharedScript? {
        if let url, SharedPlace.read(url: url, text: nil) != nil { return nil }
        let words = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let lines = words.split(whereSeparator: \.isNewline).filter { !$0.allSatisfy(\.isWhitespace) }
        return words.count > 160 || lines.count > 4 ? SharedScript(text: String(words.prefix(mostLetters))) : nil
    }

    var link: URL? {
        var parts = URLComponents()
        parts.scheme = "lens"
        parts.host = "script"
        parts.queryItems = [URLQueryItem(name: "text", value: text)]
        return parts.url
    }

    init(text: String) { self.text = text }

    init?(link: URL) {
        guard link.scheme == "lens", link.host == "script",
              let text = URLComponents(url: link, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "text" })?.value,
              !text.allSatisfy(\.isWhitespace) else { return nil }
        self.text = String(text.prefix(Self.mostLetters))
    }
}
