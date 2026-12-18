import Foundation
import JuancodeCore

/// A fresh chain name from Sonnet (juancode-jx9m.3): one headless `claude -p --model sonnet`
/// turn over the chain's name, brief, notes and member titles, answered with a short title.
public enum ChainAutoName {
    public struct Failure: LocalizedError {
        public let message: String
        public init(_ message: String) { self.message = message }
        public var errorDescription: String? { message }
    }

    /// The longest title kept; the daemon allows 200, but a card shows about this much.
    public static let maxChars = 60

    public static func prompt(name: String, brief: String?, summary: String?,
                              notes: [String], members: [String]) -> String {
        var parts = ["Current name: \(name)"]
        if let brief, !brief.isEmpty { parts.append("Brief: \(brief)") }
        if let summary, !summary.isEmpty { parts.append("Latest summary: \(summary)") }
        if !notes.isEmpty { parts.append("Recent notes:\n" + notes.map { "- \($0.prefix(300))" }.joined(separator: "\n")) }
        if !members.isEmpty { parts.append("Members:\n" + members.prefix(30).map { "- \($0)" }.joined(separator: "\n")) }
        return """
        Name this chain of coding-agent work in 2 to 6 words, sentence case, describing what it \
        is doing now. Reply with the name only: no quotes, no punctuation at the end, nothing else.

        \(parts.joined(separator: "\n\n"))
        """
    }

    /// The model's reply as a title: its first non-empty line, unquoted, trimmed and capped.
    /// Nil when nothing usable is left.
    public static func clean(_ reply: String) -> String? {
        guard let line = reply.split(whereSeparator: \.isNewline)
            .map({ $0.trimmingCharacters(in: .whitespaces) }).first(where: { !$0.isEmpty }) else { return nil }
        var name = line.trimmingCharacters(in: CharacterSet(charactersIn: "\"'`*“”‘’ "))
        if name.lowercased().hasPrefix("name:") { name = String(name.dropFirst(5)) }
        name = name.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        while name.hasSuffix(".") { name.removeLast() }
        if name.count > maxChars { name = String(name.prefix(maxChars)).trimmingCharacters(in: .whitespaces) }
        return name.isEmpty ? nil : name
    }

    public static func suggest(prompt: String, resolver: BinaryResolver = DefaultBinaryResolver()) async throws -> String {
        let result: ProcessResult
        do {
            result = try await ProcessRunner.run(
                resolver.command(for: .claude),
                ["-p", "--model", "sonnet", "--output-format", "json", "--tools", "", "--no-session-persistence"],
                cwd: NSTemporaryDirectory(), timeout: 90, stdin: prompt)
        } catch let error as ProcessError {
            throw Failure(error.timedOut ? "Sonnet did not answer in time." : error.message)
        }
        struct Envelope: Decodable { var result: String?; var is_error: Bool? }
        guard let envelope = try? JSONDecoder().decode(Envelope.self, from: Data(result.stdout.utf8)),
              envelope.is_error != true, let reply = envelope.result, let name = clean(reply) else {
            throw Failure("Sonnet did not return a name.")
        }
        return name
    }
}
