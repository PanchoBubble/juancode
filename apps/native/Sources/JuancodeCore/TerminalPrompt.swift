import Foundation

/// A question or permission dialog read off a waiting session's rendered screen
/// (juancode-zilf). The screen is the source because a pending AskUserQuestion is not in
/// the CLI's transcript until it is answered.
public struct TerminalPrompt: Equatable, Sendable {
    public var question: ProseQuestions.Question
    /// The key that picks each option, aligned with `question.options`. Empty when a key
    /// cannot pick one safely (checkboxes, opencode's button row): show it, don't send.
    public var keys: [String]
    public private(set) var commandLine: String?

    public init(question: ProseQuestions.Question, keys: [String]) {
        self.question = question; self.keys = keys
    }

    /// The key for `option`, only while `screen` still shows exactly `shown`.
    public static func key(for option: Int, shown: TerminalPrompt, screen: String) -> String? {
        guard shown.keys.indices.contains(option), parse(screen) == shown else { return nil }
        return shown.keys[option]
    }

    /// Nil when the screen holds no dialog this reader knows.
    public static func parse(_ screen: String) -> TerminalPrompt? {
        // Box edges off (opencode frames every line with one), blank lines kept.
        var lines = screen.components(separatedBy: "\n").map {
            var line = $0.trimmingCharacters(in: .whitespaces)
            while let first = line.first, "┃│".contains(first) {
                line = String(line.dropFirst()).trimmingCharacters(in: .whitespaces)
            }
            return line
        }
        dropCountdown(&lines)
        // A dialog is what sits at the bottom of the screen.
        let tail = Set(lines.indices.filter { !lines[$0].isEmpty }.suffix(8))
        if let row = tail.sorted().last(where: { lines[$0].contains("Allow once") && lines[$0].contains("Reject") }) {
            return openCodePermission(lines, buttons: row)
        }
        let footer = #/(?i)esc to cancel|enter to (select|confirm)|esc dismiss/#
        guard let end = tail.sorted().last(where: { lines[$0].contains(footer) }) else { return nil }
        let numbered = #/^(?:[❯›>]\s*)?(\d)\.\s+(.+)$/#
        func number(_ i: Int) -> Int? { lines[i].firstMatch(of: numbered).flatMap { Int($0.1) } }
        guard let first = (0..<end).last(where: { number($0) == 1 }) else { return nil }

        var labels: [String] = [], details: [[String]] = [], keys: [String] = [], closed = false
        for i in first..<end {
            if let m = lines[i].firstMatch(of: numbered), Int(m.1) == keys.count + 1 {
                keys.append(String(m.1)); labels.append(String(m.2)); details.append([]); closed = false
            } else if lines[i].isEmpty || isRule(lines[i]) {
                closed = true
            } else if !closed, !details.isEmpty {
                details[details.count - 1].append(lines[i])
            }
        }
        var options: [ProseQuestions.Option] = [], picks: [String] = [], recommended: Int?
        var checkboxes = false
        for (i, raw) in labels.enumerated() {
            // These open a text field rather than answering.
            if raw.contains(#/(?i)^(type something|type your own|chat about this)/#) { continue }
            checkboxes = checkboxes || raw.hasPrefix("[")
            let mark = #/(?i)\s*\(recommended\)/#
            if raw.contains(mark) { recommended = options.count }
            options.append(.init(label: raw.replacing(mark, with: ""), detail: details[i].joined(separator: " ")))
            picks.append(keys[i])
        }
        guard !options.isEmpty else { return nil }

        // What is asked: from the dialog's top rule, or else from the last line that asks.
        let above = lines[..<first]
        let rule = above.lastIndex(where: isRule)
        let asks = { (i: Int) in lines[i].hasSuffix("?") && !lines[i].hasPrefix("Reason:") }
        let start = rule.map { $0 + 1 } ?? max(0, first - 14)
        let found = rule != nil ? (start..<first).first(where: asks) : (start..<first).last(where: asks)
        guard let ask = found ?? (start..<first).first(where: { !lines[$0].isEmpty }) else { return nil }
        // A long question wraps: take its whole paragraph.
        var head = ask
        while head > start, !lines[head - 1].isEmpty { head -= 1 }
        let context = ((rule != nil ? Array(start..<head) : []) + Array((ask + 1)..<max(ask + 1, first)))
            .map { lines[$0] }
            // The AskUserQuestion header: a tab bar ending in Submit, or "Ask · <header>".
            .filter { !$0.isEmpty && !isRule($0) && !$0.hasPrefix("Ask ·") && !$0.contains(#/Submit\s*→?$/#)
                && !$0.allSatisfy { $0 == "╌" } }
        var prompt = TerminalPrompt(
            question: .init(text: lines[head...ask].joined(separator: " "), context: context.joined(separator: "\n"),
                            options: options, recommended: recommended),
            keys: checkboxes ? [] : picks)
        // Claude puts the description before a fenced command or after an unfenced one.
        let body = lines[start..<first]
        if let bash = body.firstIndex(of: "Bash command") {
            let fence = body.firstIndex { $0.hasPrefix("╌╌╌") }
            if let line = body.dropFirst((fence ?? bash) - start + 1).first(where: { !$0.isEmpty }),
               line != lines[ask], !line.hasPrefix("╌╌╌") {
                prompt.commandLine = "$ " + line
            }
        } else {
            prompt.commandLine = context.first { $0.hasPrefix("$ ") }
        }
        return prompt
    }

    /// Claude's auto-block warning ticks every second, which would make each read a new
    /// prompt. It may wrap, so blank everything from its "⚠" to its last words.
    private static func dropCountdown(_ lines: inout [String]) {
        for start in lines.indices where lines[start].hasPrefix("⚠") {
            var text = ""
            for end in start..<lines.count where !lines[end].isEmpty {
                text += (text.isEmpty ? "" : " ") + lines[end]
                guard text.hasSuffix("unattended session") else { continue }
                if text.contains("automatically block this request in") {
                    for i in start...end { lines[i] = "" }
                }
                break
            }
        }
    }

    private static func openCodePermission(_ lines: [String], buttons: Int) -> TerminalPrompt? {
        guard let head = lines[..<buttons].lastIndex(where: { $0.contains("Permission required") }) else { return nil }
        let context = lines[(head + 1)..<buttons].filter { !$0.isEmpty }.joined(separator: "\n")
        var prompt = TerminalPrompt(
            question: .init(text: "Permission required", context: context,
                            options: ["Allow once", "Always allow", "Reject"].map { .init(label: $0, detail: "") }),
            keys: [])
        prompt.commandLine = lines[(head + 1)..<buttons].first { $0.hasPrefix("$ ") }
        return prompt
    }

    private static func isRule(_ line: String) -> Bool { line.hasPrefix("─────") }
}
