import UIKit
import UniformTypeIdentifiers

/// "Send to Lens" in the share sheet of Apple Maps, Google Maps and anything else that shares a
/// place or a text. It reads what was shared, hands it to Lens and closes: Lens starts the drive, or
/// with a longer text opens a new script for the teleprompter (`SharedScript`).
/// Nothing is kept or sent anywhere from here.
final class ShareViewController: UIViewController {
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        Task { @MainActor in
            let shared = await read()
            let script = SharedScript.read(url: shared.url, text: shared.text)?.link
            if let link = script ?? SharedPlace.link(url: shared.url, text: shared.text) { open(link) }
            extensionContext?.completeRequest(returningItems: nil)
        }
    }

    private func read() async -> (url: URL?, text: String?) {
        var url: URL?
        var text: String?
        let items = (extensionContext?.inputItems as? [NSExtensionItem]) ?? []
        for item in items {
            if text == nil { text = item.attributedContentText?.string ?? item.attributedTitle?.string }
            for provider in item.attachments ?? [] {
                if url == nil, provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
                    url = try? await provider.loadItem(forTypeIdentifier: UTType.url.identifier) as? URL
                }
                if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier),
                   let words = try? await provider.loadItem(forTypeIdentifier: UTType.plainText.identifier) as? String {
                    // Many apps give the same words twice.
                    text = text.map { $0.contains(words) ? $0 : words.contains($0) ? words : $0 + "\n" + words } ?? words
                }
            }
        }
        return (url, text)
    }

    /// An extension cannot open another app directly; the application that hosts it can.
    private func open(_ link: URL) {
        // The application object is up the responder chain. Its `open` is hidden from
        // extensions when compiling, so it is called by name.
        let selector = sel_registerName("openURL:options:completionHandler:")
        typealias Open = @convention(c) (AnyObject, Selector, NSURL, NSDictionary, AnyObject?) -> Void
        var responder: UIResponder? = self
        while let next = responder {
            if let kind = NSClassFromString("UIApplication"), next.isKind(of: kind), next.responds(to: selector),
               let method = next.method(for: selector) {
                unsafeBitCast(method, to: Open.self)(next, selector, link as NSURL, NSDictionary(), nil)
                return
            }
            responder = next.next
        }
    }
}
