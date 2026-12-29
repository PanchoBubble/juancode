import Foundation

/// The daemon's chat projection of a session transcript (`GET /api/sessions/{id}/messages`)
/// shaped into chat rows. Shared by the desktop Assistant chat and the phone's session chat,
/// so both fold the same messages the same way.
public enum ChatTranscript {
    public struct Message: Codable, Identifiable, Equatable, Sendable {
        public let seq: UInt64
        public let role: String
        public let tool: String?
        public let text: String
        /// When it was recorded, if the transcript says.
        public let atMs: Int?
        public var id: UInt64 { seq }

        public init(seq: UInt64, role: String, tool: String?, text: String, atMs: Int? = nil) {
            self.atMs = atMs
            self.seq = seq
            self.role = role
            self.tool = tool
            self.text = text
        }
    }

    /// The `/messages` response body.
    public struct Page: Decodable, Sendable {
        public let messages: [Message]
    }

    public enum Row: Identifiable, Equatable, Sendable {
        /// `final`: the turn's last reply; the narration before it is dimmed.
        case user(Message), assistant(Message, final: Bool), tools([Message])
        /// Text the sidecar typed into the session (a finished-session update, a carried-over
        /// conversation), not something you wrote.
        case note(Message, Note)
        /// A run of session notifications and the Assistant's reactions to them, folded.
        case background([Row])
        /// The CLI's compact summary: a divider, never a bubble (juancode-ioxf).
        case compacted(Message)
        public var id: UInt64 {
            switch self {
            case let .user(m), let .assistant(m, _), let .note(m, _), let .compacted(m): m.seq
            case let .tools(ms): ms[0].seq
            case let .background(rows): rows[0].id
            }
        }
    }

    /// Starts an Assistant reply meant for the owner while it handles session notifications
    /// (a result, a blocker, a question). The oracle AGENTS.md template teaches it.
    public static let ownerMarker = "[owner]"

    public struct Note: Equatable, Sendable {
        public var sessionId: String?
        public var title: String
        public var detail: String
        /// One or two lines under the title: the RESULT status, else the output's first line.
        public var summary: String? = nil

        public init(sessionId: String?, title: String, detail: String, summary: String? = nil) {
            self.sessionId = sessionId
            self.title = title
            self.detail = detail
            self.summary = summary
        }
    }

    /// Consecutive tool calls fold into one row; thinking and tool output stay out of the chat.
    /// From a session notification until your next message, everything is background and
    /// folds into one row per run, except a reply that starts with `ownerMarker`.
    /// `openTurn`: the last turn is still running, so its latest reply stays dimmed narration.
    public static func rows(_ messages: [Message], openTurn: Bool = false) -> [Row] {
        var rows: [Row] = []
        var inner: [Row]?  // non-nil while handling notifications
        func flush() {
            if let group = inner, !group.isEmpty { rows.append(.background(closeTurns(group))) }
            if inner != nil { inner = [] }
        }
        for var m in messages {
            if m.role == "user" {
                // Codex sends AGENTS.md and its environment as user turns; they are setup, not chat.
                if m.text.hasPrefix("# AGENTS.md instructions for") || m.text.hasPrefix("<environment_context>") { continue }
                // The sidecar's `/compact` and its output are plumbing; the summary becomes the divider.
                if m.text.hasPrefix("<command-name>/compact") || m.text.hasPrefix("<local-command-") { continue }
                if isCompactSummary(m) { flush(); inner = nil; rows.append(.compacted(m)); continue }
                let note = note(m.text)
                // A `!` command's output often lands as its own user entry: it fills the command's row.
                if let out = note, out.title == shellOutputTitle {
                    if case let .note(prev, cmd)? = (inner ?? rows).last, cmd.title.hasPrefix("$ "), cmd.detail.isEmpty {
                        var merged = cmd; merged.detail = out.detail
                        if inner != nil { inner![inner!.count - 1] = .note(prev, merged) } else { rows[rows.count - 1] = .note(prev, merged) }
                        continue
                    }
                }
                if note?.title.hasPrefix("Session") == true { if inner == nil { inner = [] } } else { flush(); inner = nil }
                append(note.map { .note(m, $0) } ?? .user(m), to: &rows, &inner)
            } else if m.role == "assistant" {
                let owner = m.text.hasPrefix(ownerMarker)
                if owner {
                    m = Message(seq: m.seq, role: m.role, tool: m.tool,
                                text: m.text.dropFirst(ownerMarker.count).trimmingCharacters(in: .whitespacesAndNewlines),
                                atMs: m.atMs)
                    flush()
                }
                // Meant for the owner, so never narration, even when another one follows.
                if owner, inner != nil { rows.append(.assistant(m, final: true)) }
                else { append(.assistant(m, final: false), to: &rows, &inner) }
            } else if m.role == "toolCall" {
                append(.tools([m]), to: &rows, &inner)
            }
        }
        flush()
        return closeTurns(rows, open: openTurn)
    }

    /// Claude Code's compact summary, recorded as a user entry after its `compact_boundary`.
    public static func isCompactSummary(_ m: Message) -> Bool {
        m.role == "user" && m.text.hasPrefix("This session is being continued from a previous conversation")
    }

    private static func append(_ row: Row, to rows: inout [Row], _ inner: inout [Row]?) {
        func add(_ list: inout [Row]) {
            if case let .tools(new) = row, case let .tools(calls)? = list.last { list[list.count - 1] = .tools(calls + new) }
            else { list.append(row) }
        }
        if inner != nil { add(&inner!) } else { add(&rows) }
    }

    /// Each turn's last reply is final, so the narration before it can be dimmed.
    private static func closeTurns(_ rows: [Row], open: Bool = false) -> [Row] {
        var rows = rows
        var last: Int?
        func close() {
            if let j = last, case let .assistant(m, _) = rows[j] { rows[j] = .assistant(m, final: true) }
            last = nil
        }
        for i in rows.indices {
            switch rows[i] {
            case .assistant: last = i
            case .user, .note, .background, .compacted: close()
            case .tools: break
            }
        }
        if !open { close() }
        return rows
    }

    /// Title of a `!` command's output that arrived without its command.
    static let shellOutputTitle = "$ (output)"

    /// The text between `<tag>` and `</tag>`, trimmed; nil when the tag is absent.
    static func tag(_ name: String, in text: String) -> String? {
        guard let open = text.range(of: "<\(name)>"),
              let close = text.range(of: "</\(name)>", range: open.upperBound..<text.endIndex) else { return nil }
        return text[open.upperBound..<close.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The owner's text without Claude Code's image placeholders (`[Image #1]`), and the files
    /// the images live in (`[Image: source: …]`, written by the CLI or by juancoded's image cache).
    public static func images(_ text: String) -> (text: String, paths: [String]) {
        var paths: [String] = []
        var kept: [Substring] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("[Image: source: "), t.hasSuffix("]") {
                let path = String(t.dropFirst("[Image: source: ".count).dropLast())
                if !paths.contains(path) { paths.append(path) }
            } else { kept.append(line) }
        }
        let rest = kept.joined(separator: "\n")
            .replacingOccurrences(of: #"\[Image #\d+\]"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (rest, paths)
    }

    /// Recognises what the sidecar types into the session, so it isn't drawn as your words.
    /// Also Claude Code's own user-shaped entries: a background task's `<task-notification>`
    /// and the owner's `!` shell commands (`<bash-input>`, `<bash-stdout>`, `<bash-stderr>`).
    public static func note(_ text: String) -> Note? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("<task-notification>") {
            let status = tag("status", in: text) ?? "update"
            return Note(sessionId: nil, title: "Background task \(status)",
                        detail: tag("output-file", in: text).map { "Output: \($0)" } ?? text,
                        summary: tag("summary", in: text))
        }
        // Claude Code records an interrupt and its own slash commands as user entries.
        if text.hasPrefix("[Request interrupted by user") { return Note(sessionId: nil, title: "Stopped", detail: "") }
        if text.hasPrefix("<command-"), let name = tag("command-name", in: text) {
            return Note(sessionId: nil, title: [name, tag("command-args", in: text) ?? ""].filter { !$0.isEmpty }
                .joined(separator: " "), detail: "")
        }
        let command = text.hasPrefix("<bash-input>") ? tag("bash-input", in: text) : nil
        if command != nil || text.hasPrefix("<bash-stdout>") || text.hasPrefix("<bash-stderr>") {
            let output = [tag("bash-stdout", in: text), tag("bash-stderr", in: text)]
                .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
            return Note(sessionId: nil, title: command.map { "$ \($0)" } ?? shellOutputTitle, detail: output)
        }
        // Claude Code records a long typed notification wrapped as `<pasted_content …>`, after blank lines.
        var body = text
        if text.hasPrefix("<pasted_content") {
            var lines = text.split(separator: "\n", omittingEmptySubsequences: false).dropFirst()
            if lines.last?.trimmingCharacters(in: .whitespaces).hasPrefix("</pasted_content") == true { lines = lines.dropLast() }
            body = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if body.hasPrefix("[Session notification") {
            let lines = body.split(separator: "\n", maxSplits: 2)
            struct Payload: Decodable { let sessionId: String?; let state: String?; let output: String? }
            let payload = lines.count > 1 ? try? JSONDecoder().decode(Payload.self, from: Data(lines[1].utf8)) : nil
            let state = payload?.state.map { $0 == "idle" ? "finished" : $0 } ?? "update"
            let output = payload?.output?.isEmpty == false ? payload!.output! : nil
            let outLines = output?.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            let summary = outLines?.first { $0.lowercased().hasPrefix("status:") } ?? outLines?.first { $0 != "RESULT" }
            return Note(sessionId: payload?.sessionId, title: "Session \(state)", detail: output ?? body,
                        summary: summary)
        }
        if text.hasPrefix("[The previous conversation was closed") {
            return Note(sessionId: nil, title: "Carried over from the previous conversation", detail: text)
        }
        return nil
    }
}
