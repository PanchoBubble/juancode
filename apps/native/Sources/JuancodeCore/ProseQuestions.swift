import Foundation

/// The questions a finished turn's reply leaves for the owner, when it asks them in
/// prose instead of through chain_ask (juancode-245v): a "Questions for you:" list, a
/// RESULT block with `status: question`, or a closing line that ends in "?".
public enum ProseQuestions {
    /// The questions `reply` ends on, or nil when it asks nothing.
    public static func extract(_ reply: String) -> [String]? {
        var lines = reply.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        var resultAsks = false
        if let start = lines.lastIndex(where: { strip($0).uppercased() == "RESULT" }) {
            resultAsks = lines[start...].contains { $0.lowercased().hasPrefix("status:") && $0.lowercased().contains("question") }
            lines.removeSubrange(start...)
        }
        // A "Questions for you" style heading: the list under it, wherever it sits.
        if let heading = lines.lastIndex(where: isHeading) {
            let items = lines[(heading + 1)...].drop { $0.isEmpty }.prefix { !$0.isEmpty }
                .map(strip).filter { !$0.isEmpty }
            if !items.isEmpty { return items }
        }
        // Otherwise a question in the reply's closing lines.
        let tail = lines.filter { !$0.isEmpty }.suffix(3).map(strip)
        let asked = tail.filter { $0.hasSuffix("?") }
        if !asked.isEmpty { return asked }
        return resultAsks ? (tail.isEmpty ? ["The session has a question for you."] : tail) : nil
    }

    private static func isHeading(_ line: String) -> Bool {
        strip(line).lowercased().range(
            of: #"^(open |a few |some |\d+ )?(questions?|decisions?)( (for|from) (you|the (user|human|owner))| needed)?:?$"#,
            options: .regularExpression) != nil
    }

    /// Markdown list markers, emphasis and heading hashes off a line.
    private static func strip(_ line: String) -> String {
        line.replacingOccurrences(of: #"^(#+\s*|[-*•]\s+|\d+[.)]\s+)"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: "**", with: "")
            .trimmingCharacters(in: .whitespaces)
    }
}
