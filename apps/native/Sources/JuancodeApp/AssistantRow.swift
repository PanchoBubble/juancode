import Foundation
import Observation
import JuancodeWire

/// One row of the Assistant conversation: a transcript row, or the steps of a turn folded
/// into "Worked · N steps" so only what the Assistant says stays open.
struct AssistantRow: Identifiable, Equatable {
    enum Content: Equatable {
        case transcript(ChatTranscript.Row)
        case worked([ChatTranscript.Row])
    }
    let content: Content
    /// First thing the Assistant shows after a message: carries its name and the time.
    var speaks = false

    var id: UInt64 {
        switch content {
        case let .transcript(row): row.id
        case let .worked(steps): steps[0].id
        }
    }

    var atMs: Int? {
        switch content {
        case let .transcript(.assistant(m, _)): m.atMs
        case let .worked(steps):
            switch steps[0] {
            case let .tools(calls): calls[0].atMs
            case let .assistant(m, _): m.atMs
            default: nil
            }
        default: nil
        }
    }

    /// Tool calls plus the narration between them.
    static func steps(_ rows: [ChatTranscript.Row]) -> Int {
        rows.reduce(0) { if case let .tools(calls) = $1 { $0 + calls.count } else { $0 + 1 } }
    }

    /// `open`: the last turn is still running, so its text stays readable and only its tools fold;
    /// the newest tools are the working line's to show.
    static func fold(_ rows: [ChatTranscript.Row], open: Bool) -> [AssistantRow] {
        var out: [AssistantRow] = []
        var steps: [ChatTranscript.Row] = []
        var speaking = false
        func add(_ content: Content) {
            out.append(AssistantRow(content: content, speaks: !speaking))
            speaking = true
        }
        func flush() {
            // Text with no tool call after it belongs to the reply, not to the work.
            let work = steps.lastIndex { if case .tools = $0 { true } else { false } }.map { $0 + 1 } ?? 0
            if work > 0 { add(.worked(Array(steps[..<work]))) }
            for text in steps[work...] { add(.transcript(text)) }
            steps = []
        }
        for row in rows {
            switch row {
            case .tools, .assistant(_, final: false): steps.append(row)
            case .assistant: flush(); add(.transcript(row))
            case .user, .note, .background, .compacted:
                flush()
                out.append(AssistantRow(content: .transcript(row)))
                speaking = false
            }
        }
        if open {
            if case .tools = steps.last { steps.removeLast() }
            for row in steps { if case .tools = row { add(.worked([row])) } else { add(.transcript(row)) } }
        } else { flush() }
        return out
    }
}

/// The message being written. Its own object, so typing redraws only the composer.
@MainActor @Observable final class AssistantDraft {
    struct Quote: Equatable { var title: String; var text: String }

    var text = ""
    var files: [URL] = []
    /// The brief this message asks about; its text goes along.
    var about: Quote?
    /// Bumped to put the cursor in the composer.
    private(set) var focusRequests = 0

    func focus() { focusRequests += 1 }

    /// Puts `prompt` in the composer, after anything already typed.
    func add(_ prompt: String) {
        text = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? prompt : text + "\n\n" + prompt
        focus()
    }

    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    var canSend: Bool { !trimmed.isEmpty || !files.isEmpty }
    var message: String { about.map { trimmed + "\n\n" + Self.marker + "\($0.title)]\n\($0.text)" } ?? trimmed }

    private static let marker = "[About the brief: "
    private nonisolated static let projectMarker = "[Project for this conversation: "

    /// Goes after a conversation's first message; the control dir's instructions name it.
    static func projectNote(_ path: String) -> String { "\n\n" + projectMarker + path + "]" }

    nonisolated static func withoutProject(_ message: String) -> String {
        guard message.hasSuffix("]"), let mark = message.range(of: projectMarker, options: .backwards) else { return message }
        return message[..<mark.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A sent message without the brief that went along, and that brief's title.
    static func shown(_ message: String) -> (text: String, about: String?) {
        let message = withoutProject(message)
        guard let mark = message.range(of: marker), let end = message[mark.upperBound...].firstIndex(of: "]") else { return (message, nil) }
        return (message[..<mark.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines), String(message[mark.upperBound..<end]))
    }
}
