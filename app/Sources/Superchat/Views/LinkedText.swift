import AppKit
import SwiftUI

/// Message text with its web and email links underlined and clickable. Clicking opens the link
/// in the default browser (or mail app); other kinds of links are never opened from a message.
struct LinkedText: View {
    let text: String
    /// Links on your own (accent-coloured) bubbles are white, so they stay readable.
    let isMine: Bool

    var body: some View {
        Text(Self.attributed(text))
            .tint(isMine ? .white : .accentColor)
            .textSelection(.enabled)
            .environment(\.openURL, OpenURLAction { url in
                guard Self.isOpenable(url) else { return .discarded }
                NSWorkspace.shared.open(url)
                return .handled
            })
    }

    static func isOpenable(_ url: URL) -> Bool {
        ["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? "")
    }

    /// Finding links means scanning the text, so each message's result is kept: rows redraw
    /// often while scrolling. The cache is emptied when it grows large.
    @MainActor private static var cache: [String: AttributedString] = [:]

    @MainActor static func attributed(_ text: String) -> AttributedString {
        if let hit = cache[text] { return hit }
        let result = linkify(text)
        if cache.count > 2000 { cache.removeAll(keepingCapacity: true) }
        cache[text] = result
        return result
    }

    private static let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    private static func linkify(_ text: String) -> AttributedString {
        var result = AttributedString(text)
        // Every link has a dot ("example.com") or an "@" (email); most messages have neither.
        guard text.contains(".") || text.contains("@"), let detector else { return result }
        let ns = text as NSString
        for match in detector.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            guard let url = match.url, isOpenable(url),
                  let range = Range(match.range, in: text),
                  let lower = AttributedString.Index(range.lowerBound, within: result),
                  let upper = AttributedString.Index(range.upperBound, within: result) else { continue }
            result[lower..<upper].link = url
            result[lower..<upper].underlineStyle = .single
        }
        return result
    }
}
