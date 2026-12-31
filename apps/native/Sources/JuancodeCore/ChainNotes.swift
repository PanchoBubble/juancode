import CryptoKit
import Foundation

/// A chain's notes: the running log you and its agents write so a request made while
/// the swarm works is not lost, plus a headline summary. The file is the sidecar's
/// (`apps/oracle-mcp/src/chain-notes.ts`): one JSON object per line in
/// `~/.juancode/chain-notes/<chain id>.jsonl`. The app reads it and appends your notes.
/// Removing a note appends a line too (see `ChainNotes.setRemoved`); nothing is deleted.
public struct ChainNote: Codable, Sendable, Equatable, Identifiable {
    public var at: Int
    /// "you", or the juancode session id that wrote it.
    public var author: String
    public var authorName: String?
    /// "note", "summary", "context" or "handoff".
    public var kind: String
    public var text: String
    public var attachments: [ChainNoteAttachment]?

    /// Derived from the content because lines carry no id. Must match `noteKey` in chain-notes.ts.
    public var id: String {
        SHA256.hash(data: Data("\(at)\n\(author)\n\(kind)\n\(text)".utf8))
            .map { String(format: "%02x", $0) }.joined()
    }
    public var isSummary: Bool { kind == "summary" }
    public var byYou: Bool { author == "you" }

    public init(at: Int, author: String, authorName: String? = nil, kind: String, text: String,
                attachments: [ChainNoteAttachment]? = nil) {
        self.at = at; self.author = author; self.authorName = authorName
        self.kind = kind; self.text = text; self.attachments = attachments
    }
}

/// A file, ticket, PR, URL or image a note points at (`ChainNoteAttachment` in chain-notes.ts).
public struct ChainNoteAttachment: Codable, Sendable, Equatable, Hashable {
    /// "file", "ticket", "pr", "url" or "image".
    public var kind: String
    public var ref: String
    public init(kind: String, ref: String) { self.kind = kind; self.ref = ref }
}

public enum ChainNotes {
    public static let maxChars = 8000

    /// A reply to a question, plus the request to keep the agent's response as a note in
    /// `chainId`. Unchanged with no chain. Deterministic: the daemon treats a repeated close
    /// as the same answer only when the text is identical.
    public static func replyText(_ answer: String, savingTo chainId: String?) -> String {
        guard let chainId else { return answer }
        return answer + """


        [The owner asked to keep your response to this message. Besides replying here, post that \
        response with the chain_note tool: chain "\(chainId)", fromSessionId your own session id, \
        kind "note". Start the note with the owner's question, then the full answer, at most \
        \(maxChars) characters. Without the tool, POST the same fields plus text to \
        http://127.0.0.1:4281/api/chain-notes. Post one note, for this message only.]
        """
    }

    public static func directory() -> URL {
        if let dir = ProcessInfo.processInfo.environment["JUANCODE_CHAIN_NOTES_DIR"], !dir.isEmpty {
            return URL(fileURLWithPath: dir)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".juancode/chain-notes")
    }

    /// Nil for an id that could name a path outside the directory.
    public static func file(chainId: String, in dir: URL = directory()) -> URL? {
        let ok = !chainId.isEmpty && !chainId.hasPrefix(".")
            && chainId.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) }
        return ok ? dir.appendingPathComponent("\(chainId).jsonl") : nil
    }

    /// A removal or its undo: `{"at":…,"author":"you","op":"remove"|"restore","note":"<ChainNote.id>"}`.
    private struct Edit: Codable {
        var at: Int
        var author = "you"
        var op: String
        var note: String
    }

    /// Oldest first, without removed notes; a torn line is skipped.
    public static func read(chainId: String, in dir: URL = directory()) -> [ChainNote] {
        guard let url = file(chainId: chainId, in: dir),
              let data = try? Data(contentsOf: url) else { return [] }
        let decoder = JSONDecoder()
        var notes: [ChainNote] = []
        var removed: Set<String> = []
        for line in data.split(separator: UInt8(ascii: "\n")) {
            if let note = try? decoder.decode(ChainNote.self, from: Data(line)) {
                notes.append(note)
            } else if let edit = try? decoder.decode(Edit.self, from: Data(line)) {
                if edit.op == "remove" { removed.insert(edit.note) }
                if edit.op == "restore" { removed.remove(edit.note) }
            }
        }
        return removed.isEmpty ? notes : notes.filter { !removed.contains($0.id) }
    }

    /// Hide a note from every reader, or bring it back. Both only append a line, so undo works
    /// whatever was written in between.
    public static func setRemoved(_ removed: Bool, note: ChainNote, chainId: String,
                                  in dir: URL = directory()) throws {
        try appendLine(Edit(at: Int(Date().timeIntervalSince1970 * 1000), op: removed ? "remove" : "restore",
                            note: note.id), chainId: chainId, in: dir)
    }

    /// Append one note as a single O_APPEND write, so it cannot interleave with the
    /// sidecar's. Returns the note written.
    @discardableResult
    public static func append(chainId: String, text: String, summary: Bool = false,
                              attachments: [ChainNoteAttachment] = [],
                              in dir: URL = directory()) throws -> ChainNote {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= maxChars else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        let note = ChainNote(at: Int(Date().timeIntervalSince1970 * 1000), author: "you",
                             kind: summary ? "summary" : "note", text: trimmed,
                             attachments: attachments.isEmpty ? nil : attachments)
        try appendLine(note, chainId: chainId, in: dir)
        return note
    }

    private static func appendLine(_ value: some Encodable, chainId: String, in dir: URL) throws {
        guard let url = file(chainId: chainId, in: dir) else { throw CocoaError(.fileWriteInvalidFileName) }
        var line = try JSONEncoder().encode(value)
        line.append(UInt8(ascii: "\n"))
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fd = open(url.path, O_WRONLY | O_APPEND | O_CREAT, 0o644)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { close(fd) }
        let written = line.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        guard written == line.count else { throw CocoaError(.fileWriteUnknown) }
    }
}
