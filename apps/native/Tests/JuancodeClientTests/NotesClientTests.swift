import Foundation
import Hummingbird
import HummingbirdTesting
import HummingbirdWebSocket
import JuancodeCore
import Testing

@testable import JuancodeClient

/// The standalone notes on the client (juancode-29s.2), over a real socket against a
/// stand-in that answers like `juancoded`: a `noteResult`, then the whole note.
@Suite struct NotesClientTests {
    @Test func aConflictHandsBackTheCurrentNoteAndTheBookFollowsTheChanges() async throws {
        let daemon = NoteDaemon()
        try await withNoteDaemon(daemon) { core in
            let log = NoteLog()
            let cancel = core.subscribeNotes { log.record($0) }
            defer { cancel() }
            let made = try await core.createNote(NoteFields(title: "One", body: "b"))
            #expect(made.revision == 1)
            var fields = NoteFields(made)
            fields.title = "Two"
            let updated = try await core.updateNote(made.id, revision: 1, fields: fields)
            #expect(updated.revision == 2)
            let error = await #expect(throws: NoteError.self) {
                try await core.updateNote(made.id, revision: 1, fields: fields)
            }
            #expect(error?.code == "note-conflict")
            #expect(error?.currentNote == updated)
            for _ in 0..<100 where log.last?[made.id]?.title != "Two" { await Nap.duration(.milliseconds(30)) }
            #expect(log.last?.notes == [updated])

            // An update is a full replacement, so a cleared field is a null, never absent.
            let sent = try #require(daemon.frames.first { $0["type"] as? String == "updateNote" })
            #expect(sent["targetDate"] is NSNull)
            #expect(sent["chainId"] is NSNull)
        }
    }

    @Test func aCoreWithoutNotesIsSentNothingAndEveryRequestIsRefused() async throws {
        let daemon = NoteDaemon(capabilities: ["chains"])
        try await withNoteDaemon(daemon) { core in
            let log = NoteLog()
            _ = core.subscribeNotes { log.record($0) }
            #expect(log.last?.notes.isEmpty == true)
            let error = await #expect(throws: NoteError.self) {
                try await core.createNote(NoteFields(title: "One", body: ""))
            }
            #expect(error?.code == "notes-unavailable")
            #expect(!daemon.frames.contains { ($0["type"] as? String)?.contains("Note") == true })
        }
    }

    @Test func aLateOlderRevisionDoesNotReplaceTheSnapshot() {
        var book = NoteBook([Note(id: "n", title: "New", body: "", revision: 3)])
        book.upsert(Note(id: "n", title: "Old", body: "", updatedAt: 9, revision: 2))
        #expect(book["n"]?.title == "New")
    }
}

private final class NoteDaemon: @unchecked Sendable {
    private let lock = NSLock()
    private var received: [[String: Any]] = []
    private var note: [String: Any]?
    let capabilities: [String]

    init(capabilities: [String] = ["notes"]) { self.capabilities = capabilities }

    var frames: [[String: Any]] { lock.withLock { received } }

    func replies(to frame: [String: Any]) -> [String] {
        lock.withLock {
            received.append(frame)
            let type = frame["type"] as? String ?? ""
            if type == "subscribeNotes" { return [noteJSON(["type": "notes", "notes": note.map { [$0] } ?? []])] }
            guard type == "createNote" || type == "updateNote" else { return [] }
            var result: [String: Any] = ["type": "noteResult", "op": "op", "requestId": frame["requestId"] ?? ""]
            let held = note?["revision"] as? Int ?? 0
            if type == "updateNote", frame["revision"] as? Int != held {
                result["ok"] = false
                result["error"] = "note-conflict"
                result["currentNote"] = note
                return [noteJSON(result)]
            }
            var next = frame
            next["type"] = nil
            next["requestId"] = nil
            next["id"] = "n-1"
            next["revision"] = held + 1
            next["createdAt"] = 1
            next["updatedAt"] = held + 1
            note = next
            result["ok"] = true
            result["note"] = next
            return [noteJSON(result), noteJSON(["type": "note", "note": next])]
        }
    }
}

private final class NoteLog: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: NoteBook?
    func record(_ book: NoteBook) { lock.withLock { stored = book } }
    var last: NoteBook? { lock.withLock { stored } }
}

private func noteJSON(_ object: Any) -> String {
    String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self)
}

private func withNoteDaemon(
    _ daemon: NoteDaemon, _ body: @escaping @Sendable (RustCoreClient) async throws -> Void
) async throws {
    let mirrorPath = (NSTemporaryDirectory() as NSString)
        .appendingPathComponent("juancode-notes-\(UUID().uuidString).db")
    defer {
        for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: mirrorPath + suffix) }
    }
    let router = Router(context: BasicWebSocketRequestContext.self)
    router.ws("/ws") { inbound, outbound, _ in
        try await outbound.writeTextMessage(noteJSON([
            "type": "serverInfo", "protocolVersion": 1, "clientId": "t", "capabilities": daemon.capabilities,
        ]))
        for try await message in inbound.messages(maxSize: 1 << 20) {
            guard case .text(let text) = message,
                  let frame = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
            else { continue }
            for line in daemon.replies(to: frame) { try await outbound.writeTextMessage(line) }
        }
    }
    let app = Application(
        router: Router(), server: .http1WebSocketUpgrade(webSocketRouter: router),
        configuration: .init(address: .hostname("127.0.0.1", port: 0), serverName: "note-daemon"))
    try await app.test(.live) { client in
        let port = try #require(client.port)
        let core = try await Task.detached {
            try RustCoreClient.connect(baseURL: "http://localhost:\(port)", mirrorPath: mirrorPath, timeout: 5)
        }.value
        defer { core.shutdown() }
        try await body(core)
    }
}
