import Foundation

/// The questions a finished turn's reply leaves for the owner, when it asks them in
/// prose instead of through chain_ask (juancode-245v): a "Questions for you:" list, a
/// RESULT block with `status: question`, or a closing line that ends in "?".
public enum ProseQuestions {
    public struct Option: Equatable, Sendable {
        /// What choosing it sends back, so it keeps the agent's own wording.
        public var label: String
        public var detail: String
    }

    public struct Question: Equatable, Sendable {
        public var text: String
        /// What it is about: the rest of its list item, or the sentences before it.
        public var context: String
        public var options: [Option]
        public var recommended: Int?
        /// The number the agent's own list gave it, which a combined reply reuses.
        public var number: Int?

        public init(text: String, context: String = "", options: [Option] = [],
                    recommended: Int? = nil, number: Int? = nil) {
            self.text = text; self.context = context; self.options = options
            self.recommended = recommended; self.number = number
        }

        /// The question followed by its context, as a card shows it.
        public var body: String { context.isEmpty ? text : text + "\n" + context }
    }

    /// One card's answer: the option picked and the note, either may be empty.
    public static func answer(option: String?, note: String) -> String {
        let note = note.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let option, !option.isEmpty else { return note }
        return note.isEmpty ? option : "\(option) — \(note)"
    }

    /// The single reply sent for a set of questions, `answers` aligned with them: a lone
    /// question's answer as it is, several numbered by question ("1. … 2. …"), skipping
    /// the unanswered so each number still names its question. `numbers` are the agent's own.
    public static func combine(_ answers: [String], numbers: [Int?] = []) -> String {
        let trimmed = answers.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        if trimmed.count == 1 { return trimmed[0] }
        return trimmed.enumerated().filter { !$0.element.isEmpty }.map { index, answer in
            let number = numbers.indices.contains(index) ? numbers[index] : nil
            return "\(number ?? index + 1). \(answer)"
        }.joined(separator: "\n")
    }

    /// The questions `reply` ends on, or nil when it asks nothing.
    public static func extract(_ reply: String) -> [Question]? {
        var fenced = false
        let raw = reply.components(separatedBy: .newlines)
        // Code never asks: blank it out, keeping line positions.
        let lines = raw.map { line -> String in
            if line.trimmingCharacters(in: .whitespaces).hasPrefix("```") { fenced.toggle(); return "" }
            return fenced ? "" : line
        }
        // A "Questions for you" style heading: what is under it, wherever it sits,
        // including after the RESULT block.
        if let heading = lines.lastIndex(where: isHeading) {
            let section = lines[(heading + 1)...].prefix { !isResult($0) && !$0.hasPrefix("#") && $0 != "---" }
            let questions = list(Array(section))
            if !questions.isEmpty { return questions }
        }
        // The RESULT block may itself be fenced, so it is found in the raw lines.
        let start = raw.lastIndex(where: isResult)
        let resultAsks = start.map { raw[$0...].contains {
            let line = $0.trimmingCharacters(in: .whitespaces).lowercased()
            return line.hasPrefix("status:") && line.contains("question")
        } } ?? false
        let before = Array(lines[..<(start ?? lines.endIndex)])
        let asked = closing(before)
        if !asked.isEmpty { return asked }
        guard resultAsks else { return nil }
        // Unclear: the closing passage as written, not the caveats after it.
        let passage = paragraphs(before).map { $0.map(strip).joined(separator: "\n") }
            .filter { !$0.hasPrefix("Not checked") && !$0.hasPrefix("Skipped") }.suffix(2).joined(separator: "\n\n")
        return [Question(text: passage.isEmpty ? "The session has a question for you." : passage)]
    }

    private struct Line {
        enum Marker: Equatable { case number(Int), bullet, letter }
        var indent: Int
        var marker: Marker?
        /// Without its marker, except a letter, which is how the agent names the option.
        var text: String
        var blankBefore: Bool
    }

    private static func parse(_ lines: [String]) -> [Line] {
        var out: [Line] = []
        var blank = false
        for line in lines {
            var text = line.trimmingCharacters(in: .whitespaces)
            if text.isEmpty { blank = true; continue }
            let indent = line.prefix { $0 == " " || $0 == "\t" }.count
            var marker: Line.Marker?
            if let m = text.prefixMatch(of: #/(\d+)[.)]\s+/#) {
                marker = .number(Int(m.1) ?? 0); text = String(text[m.range.upperBound...])
            } else if let m = text.prefixMatch(of: #/[-*•]\s+/#) {
                marker = .bullet; text = String(text[m.range.upperBound...])
            } else if text.prefixMatch(of: #/(\([a-zA-Z]\)|[a-zA-Z]\))\s+|[a-hA-H]\.\s+/#) != nil {
                marker = .letter
            }
            out.append(Line(indent: indent, marker: marker, text: text, blankBefore: blank))
            blank = false
        }
        return out
    }

    /// The questions in the section under a heading.
    private static func list(_ section: [String]) -> [Question] {
        let lines = parse(section)
        guard let first = lines.firstIndex(where: { $0.marker != nil }) else {
            // Plain paragraphs: the first, and any after it that also ask.
            return paragraphs(section).enumerated().prefix { $0.offset == 0 || $0.element.joined().contains("?") }
                .map { question(joined($0.element.map(strip))) }
        }
        let lead = joined(lines[..<first].map(\.text))
        let numbered = lines.indices.filter { if case .number = lines[$0].marker { true } else { false } }
        let marked = numbered.isEmpty ? lines.indices.filter { lines[$0].marker == .bullet } : numbered
        guard let indent = marked.map({ lines[$0].indent }).min() else { return [passage(section)] }
        let tops = marked.filter { lines[$0].indent == indent }
        // The list ends at an unindented paragraph after its last item.
        let end = lines.indices.first {
            $0 > tops[tops.count - 1] && lines[$0].blankBefore && lines[$0].marker == nil && lines[$0].indent <= indent
        } ?? lines.endIndex
        let items = tops.indices.map { i in
            Array(lines[tops[i]..<(i + 1 < tops.count ? tops[i + 1] : end)])
        }
        let allAsk = items.allSatisfy { $0[0].text.contains("?") }
        let noneAsk = !items.contains { $0[0].text.contains("?") }
        // "Which one?" followed by the choices.
        if lead.contains("?"), numbered.isEmpty ? !allAsk : noneAsk {
            return [question(lead, options: items.map(option))]
        }
        if numbered.isEmpty && !allAsk { return [passage(section)] }
        return items.map { item in
            var head = [item[0].text], extra: [String] = [], options: [[Line]] = []
            for line in item.dropFirst() {
                if line.marker != nil && (line.indent > item[0].indent || line.marker == .letter),
                   options.first.map({ line.indent <= $0[0].indent }) ?? true {
                    options.append([line])
                } else if line.blankBefore && line.indent <= item[0].indent {
                    extra.append(line.text)
                } else if !options.isEmpty {
                    options[options.count - 1].append(line)
                } else {
                    head.append(line.text)
                }
            }
            var out = question(joined(head), options: options.map(option))
            out.context = joined([out.context] + extra)
            if case let .number(n) = item[0].marker { out.number = n }
            return out
        }
    }

    /// Questions in the closing lines of a reply with no heading.
    private static func closing(_ lines: [String]) -> [Question] {
        let parsed = parse(lines)
        guard !parsed.isEmpty else { return [] }
        // Choices: a list right before the closing question, or right after a question.
        var end = parsed.count
        var close: String?
        if let last = parsed.last, last.marker == nil, last.indent == 0, strip(last.text).hasSuffix("?") {
            close = strip(last.text); end -= 1
        }
        var start = end
        while start > 0, parsed[start - 1].marker != nil || parsed[start - 1].indent > 0 { start -= 1 }
        if start < end, let indent = parsed[start..<end].filter({ $0.marker != nil }).map(\.indent).min() {
            var items: [[Line]] = []
            for line in parsed[start..<end] {
                if line.marker != nil && line.indent == indent { items.append([line]) }
                else if !items.isEmpty { items[items.count - 1].append(line) }
            }
            let options = items.map(option)
            let lead = start > 0 ? strip(parsed[start - 1].text) : ""
            let asks = options.contains { $0.0.label.hasSuffix("?") }
            if options.count > 1, !asks {
                if let close, items.contains(where: { $0[0].marker == .letter }) || options.contains(where: \.1)
                    || close.lowercased().contains(#/\b(which|options?|pick|prefer|choose)\b/#) {
                    var out = question(close, options: options)
                    out.context = joined([out.context, lead])
                    return [out]
                }
                if close == nil, lead.hasSuffix("?") || (lead.hasSuffix(":") && lead.contains("?")) {
                    return [question(lead, options: options)]
                }
            }
        }
        let blocks = paragraphs(lines)
        let flat = blocks.enumerated().flatMap { block, lines in lines.indices.map { (block: block, line: $0) } }
        var out: [Question] = []
        for (i, at) in flat.enumerated().suffix(3) {
            let text = strip(blocks[at.block][at.line])
            guard text.hasSuffix("?") else { continue }
            // "Why did it fail?" answered by the next line is rhetorical.
            if i + 1 < flat.count, text.lowercased().prefixMatch(of: #/(why|how|so what|the (catch|problem|result))\b/#) != nil,
               !strip(blocks[flat[i + 1].block][flat[i + 1].line]).hasSuffix("?") { continue }
            var context = blocks[at.block][..<at.line].map(strip).filter { !$0.hasSuffix("?") }
            if context.isEmpty, out.isEmpty, at.block > 0, blocks[at.block].count == 1,
               !parse(blocks[at.block - 1]).contains(where: { $0.marker != nil }) {
                context = blocks[at.block - 1].map(strip)
            }
            out.append(Question(text: text, context: context.joined(separator: "\n")))
        }
        return out
    }

    private static func question(_ head: String, options: [(Option, Bool)] = []) -> Question {
        let (title, rest) = bold(head)
        return Question(text: title, context: rest, options: options.map(\.0),
                        recommended: options.firstIndex(where: \.1))
    }

    /// An option from its lines, and whether the agent recommends it.
    private static func option(_ lines: [Line]) -> (Option, Bool) {
        var text = joined(lines.map(\.text))
        let mark = #/\s*\((recommended|my pick)\)/#.ignoresCase()
        let recommended = text.contains(mark)
        text.replace(mark, with: "")
        let (label, detail) = bold(text)
        return (Option(label: label, detail: detail), recommended)
    }

    /// "**Title:** rest" split in two; anything else is all title.
    private static func bold(_ text: String) -> (String, String) {
        let plain = { (s: Substring) in s.replacingOccurrences(of: "**", with: "").trimmingCharacters(in: .whitespaces) }
        guard let m = text.prefixMatch(of: #/((?:\(?[a-zA-Z][.)]\s+)?)\*\*(.+?)\*\*/#) else { return (plain(text[...]), "") }
        var title = String(m.1) + plain(m.2)
        if title.hasSuffix(":") { title.removeLast() }
        let rest = text[m.range.upperBound...].drop { " :—–-".contains($0) }
        return (title, plain(rest))
    }

    /// A section whose structure is unclear, shown whole.
    private static func passage(_ section: [String]) -> Question {
        Question(text: section.joined(separator: "\n").replacingOccurrences(of: "**", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private static func paragraphs(_ lines: [String]) -> [[String]] {
        lines.split { $0.trimmingCharacters(in: .whitespaces).isEmpty }.map(Array.init)
    }

    private static func joined(_ lines: [String]) -> String {
        lines.filter { !$0.isEmpty }.joined(separator: " ")
    }

    private static func isResult(_ line: String) -> Bool { strip(line).uppercased() == "RESULT" }

    /// ["Yes", "No"] when `ask` opens with a yes/no question ("Are the edits yours?"),
    /// else []. A question offering alternatives ("A or B?") gets none.
    public static func yesNoOptions(_ ask: String) -> [String] {
        guard let end = ask.firstIndex(of: "?") else { return [] }
        let first = ask[..<end].lowercased()
        let opener = #"^(are|is|am|was|were|do|does|did|should|shall|can|could|will|would|may|might|must|have|has|had|want|ok|okay)\b"#
        guard first.range(of: opener, options: .regularExpression) != nil,
              first.range(of: #"\bor\b"#, options: .regularExpression) == nil else { return [] }
        return ["Yes", "No"]
    }

    private static func isHeading(_ line: String) -> Bool {
        strip(line).lowercased().range(
            of: #"^(open |a few |some |\d+ )?(questions?|decisions?)( (for|from) (you|the (user|human|owner))| needed)?:?$"#,
            options: .regularExpression) != nil
    }

    /// Markdown list markers, emphasis and heading hashes off a line.
    private static func strip(_ line: String) -> String {
        line.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: #"^(#+\s*|[-*•]\s+|\d+[.)]\s+)"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: "**", with: "")
            .trimmingCharacters(in: .whitespaces)
    }
}
