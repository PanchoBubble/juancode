import Foundation

/// Only daemon-persisted completion results enter the output inbox. Questions have
/// their own lifecycle and cannot be acknowledged by an output action.
public enum OutputInbox {
    public static func scoped(_ savedResults: [AttentionItem], project: String?) -> [AttentionItem] {
        guard let project else { return savedResults }
        return savedResults.filter { $0.result.map { mainCheckoutFolder($0.session.cwd) } == project }
    }

    public static func page(_ items: [AttentionItem], index: Int, size: Int = 3) -> [AttentionItem] {
        let size = max(1, size)
        let start = min(max(0, index), max(0, (items.count - 1) / size)) * size
        return Array(items.dropFirst(start).prefix(size))
    }

    // CSI (`ESC [ … final`), OSC (`ESC ] … BEL | ESC \`), then any other two-byte escape.
    private static let ansi = try! NSRegularExpression(
        pattern: "\u{1B}\\[[0-?]*[ -/]*[@-~]|\u{1B}\\[[0-?]*[ -/]*\\z|\u{1B}\\][^\u{07}\u{1B}]*(?:\u{07}|\u{1B}\\\\)|\u{1B}[@-Z\\\\-_]")

    /// Terminal scrapes and legacy saved output can carry raw escape sequences; drop them
    /// (and any other control byte) so the text is safe to show. `\r\n` and a lone `\r` become `\n`.
    public static func stripANSI(_ text: String) -> String {
        let range = NSRange(text.startIndex..., in: text)
        let bare = ansi.stringByReplacingMatches(in: text, range: range, withTemplate: "")
            .replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        return String(String.UnicodeScalarView(bare.unicodeScalars.filter {
            $0 == "\n" || $0 == "\t" || ($0.value >= 0x20 && $0.value != 0x7F)
        }))
    }

    public static func orPlaceholder(_ text: String) -> String { text.isEmpty ? "No output saved." : text }

    /// One flowing line of plain prose for a card preview: no ANSI, no markdown markers, no blank lines.
    public static func preview(_ text: String) -> String {
        // Cards render on every layout pass and saved output can be hundreds of KB.
        let head = stripANSI(String(text.prefix(4000)))
        var fenced = false
        var parts: [String] = []
        for raw in head.split(separator: "\n", omittingEmptySubsequences: true) {
            var line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("```") { fenced.toggle(); continue }
            if !fenced {
                line = String(line.drop { $0 == "#" || $0 == ">" || $0 == " " })
                for marker in ["- ", "* ", "+ "] where line.hasPrefix(marker) { line.removeFirst(2); break }
                line = (try? AttributedString(markdown: line, options: .init(interpretedSyntax: .inlineOnly)))
                    .map { String($0.characters) } ?? line
            }
            line = line.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            if !line.isEmpty { parts.append(line) }
        }
        return parts.joined(separator: " ")
    }
}

/// A bounded Undo window reserves exact result versions before acknowledging them.
/// Persist this transaction before showing rows as read. A new result (even on the
/// same session) cannot be consumed by the original Mark all snapshot.
public struct OutputReadTransaction: Codable, Equatable, Sendable {
    public struct Version: Codable, Hashable, Sendable {
        public let id: String
        public let updatedAt: Int64
        public init(_ item: AttentionItem) {
            id = item.id
            updatedAt = item.updatedAt
        }
    }
    public let id: UUID
    public let versions: [Version]
    public let expires: Date

    public init(items: [AttentionItem], now: Date = Date(), extending previous: OutputReadTransaction? = nil) {
        id = UUID()
        let additions = items.filter(\.isUnreadResult)
        let ids = Set(additions.map(\.id))
        versions = (previous?.versions ?? []).filter { !ids.contains($0.id) }
            + additions.map(Version.init)
        expires = now.addingTimeInterval(8)
    }
    public func contains(_ item: AttentionItem) -> Bool {
        item.result != nil && versions.contains(Version(item))
    }
    public func pending(in items: [AttentionItem]) -> [AttentionItem] {
        items.filter { $0.isUnreadResult && contains($0) }
    }
}
