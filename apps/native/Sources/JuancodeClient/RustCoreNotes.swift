import Foundation
import JuancodeCore

/// The standalone notes over the wire (capability `notes`, juancode-29s.2). Not a
/// chain's notes log, which is a file the sidecar keeps (`JuancodeCore/ChainNotes`).
extension RustCoreClient {
    static let noteRequestTimeout: TimeInterval = 10

    func ensureNoteSubscription() {
        guard supports(.notes) else { return }
        let send: Bool = lock.withLock {
            guard !noteSubscribed, !noteListeners.isEmpty else { return false }
            noteSubscribed = true
            return true
        }
        if send { connection.send(["type": "subscribeNotes"]) }
    }

    public func subscribeNotes(_ onBook: @escaping @Sendable (NoteBook) -> Void) -> @Sendable () -> Void {
        guard supports(.notes) else {
            onBook(NoteBook())
            return {}
        }
        let (token, known) = lock.withLock { () -> (Int, NoteBook?) in
            let token = nextListenerToken
            nextListenerToken += 1
            noteListeners[token] = onBook
            return (token, noteBook)
        }
        ensureNoteSubscription()
        if let known { onBook(known) }
        return { [weak self] in
            guard let self else { return }
            lock.withLock { _ = noteListeners.removeValue(forKey: token) }
        }
    }

    public func getNote(_ id: String) async throws -> Note {
        try await noteRequestForOne(["type": "getNote", "id": id])
    }

    public func searchNotes(_ search: NoteSearch = NoteSearch()) async throws -> NoteSearchResult {
        var frame: [String: Any] = ["type": "searchNotes", "limit": search.limit, "offset": search.offset]
        if let query = search.query { frame["query"] = query }
        frame["state"] = search.state?.rawValue ?? "all"
        if let chainId = search.chainId { frame["chainId"] = chainId }
        if let from = search.targetDateFrom { frame["targetDateFrom"] = from }
        if let to = search.targetDateTo { frame["targetDateTo"] = to }
        let reply = try await noteRequest(frame)
        guard let notes = reply.notes, let total = reply.total else { throw NoteError("note-invalid-response") }
        return NoteSearchResult(notes: notes, total: total)
    }

    public func createNote(_ fields: NoteFields) async throws -> Note {
        try await noteRequestForOne(noteFrame("createNote", fields: fields))
    }

    public func updateNote(_ id: String, revision: Int, fields: NoteFields) async throws -> Note {
        var frame = noteFrame("updateNote", fields: fields)
        frame["id"] = id
        frame["revision"] = revision
        return try await noteRequestForOne(frame)
    }

    /// Nullable fields go out as an explicit null: an update is a full replacement.
    private func noteFrame(_ type: String, fields: NoteFields) -> [String: Any] {
        [
            "type": type,
            "title": fields.title,
            "body": fields.body,
            "targetDate": fields.targetDate as Any? ?? NSNull(),
            "projectCwd": fields.projectCwd as Any? ?? NSNull(),
            "beadsIssueId": fields.beadsIssueId as Any? ?? NSNull(),
            "chainId": fields.chainId as Any? ?? NSNull(),
            "state": fields.state.rawValue,
        ]
    }

    /// One request, correlated on its `requestId`. Silence is a failure, never a success.
    private func noteRequest(_ frame: [String: Any]) async throws -> NoteReply {
        guard supports(.notes) else { throw NoteError("notes-unavailable") }
        let waiter = ChangesWaiter()
        let requestId = lock.withLock { () -> String in
            let id = "note-\(nextNoteId)"
            nextNoteId += 1
            noteWaiters[id] = waiter
            return id
        }
        var body = frame
        body["requestId"] = requestId
        connection.send(body)
        defer { lock.withLock { noteWaiters[requestId] = nil } }
        guard let answer = await waiter.wait(timeout: Self.noteRequestTimeout) else {
            throw NoteError("note-timeout")
        }
        if let lost = answer.error { throw NoteError(lost) }
        guard let data = answer.result,
              let reply = try? JSONDecoder().decode(NoteReply.self, from: data)
        else { throw NoteError("note-invalid-response") }
        guard reply.ok else {
            throw NoteError(reply.error ?? "note-store-failed", field: reply.field,
                            currentNote: reply.currentNote)
        }
        return reply
    }

    private func noteRequestForOne(_ frame: [String: Any]) async throws -> Note {
        guard let note = try await noteRequest(frame).note else { throw NoteError("note-invalid-response") }
        return note
    }

    /// The three note frames. Called from the frame switch.
    func handleNoteFrame(_ type: String, _ body: [String: Any]) {
        switch type {
        case "noteResult":
            guard let requestId = body["requestId"] as? String else { return }
            let waiter = lock.withLock { noteWaiters.removeValue(forKey: requestId) }
            waiter?.deliver(["result": body])
        case "notes":
            let notes = (body["notes"] as? [Any] ?? []).compactMap { Self.decodeJSON(Note.self, $0) }
            publishNotes { $0.replace(with: notes) }
        case "note":
            guard let note = Self.decodeJSON(Note.self, body["note"]) else { return }
            publishNotes { $0.upsert(note) }
        default:
            return
        }
    }

    private func publishNotes(_ apply: (inout NoteBook) -> Void) {
        let (book, listeners) = lock.withLock { () -> (NoteBook, [@Sendable (NoteBook) -> Void]) in
            var book = noteBook ?? NoteBook()
            apply(&book)
            noteBook = book
            return (book, Array(noteListeners.values))
        }
        for listener in listeners { listener(book) }
    }
}

/// A `noteResult` as this client reads it.
private struct NoteReply: Decodable {
    var ok: Bool
    var note: Note?
    var notes: [Note]?
    var total: Int?
    var error: String?
    var field: String?
    var currentNote: Note?
}

/// A note operation the core refused or never confirmed. `code` is the core's
/// (`note-conflict`, `note-not-found`, …) or this client's (`note-timeout`,
/// `note-connection-lost`, `notes-unavailable`).
public struct NoteError: LocalizedError, Equatable {
    public let code: String
    public let field: String?
    public let currentNote: Note?

    public init(_ code: String, field: String? = nil, currentNote: Note? = nil) {
        self.code = code
        self.field = field
        self.currentNote = currentNote
    }

    public var errorDescription: String? {
        switch code {
        case "note-not-found": return "That note no longer exists."
        case "note-conflict": return "The note changed after this revision was read. Rebase against currentNote before updating."
        case "note-invalid": return "The note is invalid\(field.map { " at \($0)" } ?? "")."
        case "note-chain-not-found": return "That chain no longer exists."
        case "notes-unavailable": return "This core does not support notes."
        case "note-timeout": return "The core did not answer the note request."
        case "note-connection-lost": return "The connection dropped before the core answered."
        default: return "The note operation failed (\(code))."
        }
    }
}
