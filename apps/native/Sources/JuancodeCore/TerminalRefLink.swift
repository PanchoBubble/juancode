import Foundation

/// Resolves a ⌘-clicked word in agent output to something juancode knows: a session id,
/// a chain slug or a beads ticket. Agents print these as plain (inline-code) text, so
/// there is no link to follow; the word is matched against what the app has loaded.
public enum TerminalRefLink: Equatable, Sendable {
    case session(String)
    case chain(String)
    /// A ticket id as the tracker spells it (short forms like `3m0.2` expanded).
    case ticket(String)

    /// The word spanning `column` on `line`: a run of id characters, so a token like
    /// `oracle-3m0.10` or a UUID comes back whole without the prose around it.
    public static func word(in line: String, column: Int) -> String? {
        let chars = Array(line)
        guard column >= 0, column < chars.count else { return nil }
        let isWord: (Character) -> Bool = { $0.isLetter || $0.isNumber || "-_.".contains($0) }
        guard isWord(chars[column]) else { return nil }
        var lo = column, hi = column
        while lo > 0, isWord(chars[lo - 1]) { lo -= 1 }
        while hi + 1 < chars.count, isWord(chars[hi + 1]) { hi += 1 }
        return String(chars[lo...hi])
    }

    /// Match `word` against the known ids. Surrounding punctuation is ignored (a
    /// sentence-ending dot, parentheses, backticks). A ticket matches exactly, or by
    /// its prefix-less short form (`3m0.2` for `oracle-3m0.2`) when that is unambiguous.
    public static func resolve(_ word: String, sessionIds: [String], chainSlugs: [String],
                               ticketIds: [String]) -> TerminalRefLink? {
        let token = word.trimmingCharacters(in: CharacterSet(charactersIn: "`'\"()[]{}<>.,:;!?").union(.whitespaces))
        guard !token.isEmpty else { return nil }
        if let id = sessionIds.first(where: { $0.caseInsensitiveCompare(token) == .orderedSame }) {
            return .session(id)
        }
        if chainSlugs.contains(token) { return .chain(token) }
        if ticketIds.contains(token) { return .ticket(token) }
        let short = ticketIds.filter { $0.hasSuffix("-" + token) }
        return short.count == 1 ? .ticket(short[0]) : nil
    }

    /// Where known ticket ids (full form only) sit in `text`, for rendering them as links
    /// where there is no terminal to ⌘-click, like the chain notes panel.
    public static func ticketSpans(in text: String, ticketIds: [String]) -> [(range: Range<String.Index>, id: String)] {
        let ids = Set(ticketIds)
        var spans: [(range: Range<String.Index>, id: String)] = []
        var i = text.startIndex
        while i < text.endIndex {
            guard text[i].isLetter || text[i].isNumber else { i = text.index(after: i); continue }
            var j = i
            while j < text.endIndex, text[j].isLetter || text[j].isNumber || "-_.".contains(text[j]) { j = text.index(after: j) }
            // A sentence-ending dot is not part of the id.
            var end = j
            while end > i, text[text.index(before: end)] == "." { end = text.index(before: end) }
            if ids.contains(String(text[i..<end])) { spans.append((i..<end, String(text[i..<end]))) }
            i = j
        }
        return spans
    }

    /// `text` with ` (title)` after each known ticket id, so a reader sees what it is about
    /// without a tooltip (SwiftUI `Text` has none per run). An id the writer already
    /// followed with a parenthesis, or one with no known title, is left as written.
    public static func titled(_ text: String, titles: [String: String]) -> String {
        var out = text
        for span in ticketSpans(in: text, ticketIds: Array(titles.keys)).reversed() {
            guard let title = titles[span.id], !title.isEmpty,
                  !text[span.range.upperBound...].hasPrefix(" (") else { continue }
            let short = title.count > 60 ? title.prefix(59) + "…" : Substring(title)
            let at = out.index(out.startIndex, offsetBy: text.distance(from: text.startIndex, to: span.range.upperBound))
            out.insert(contentsOf: " (\(short))", at: at)
        }
        return out
    }
}
