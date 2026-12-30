import Foundation
import Testing
import JuancodeCore
@testable import JuancodeServer

/// The note frames (juancode-29s.2) in the shapes `wire.rs` and `native-events.ts` write.
@Suite struct NoteFrameTests {
    private func decode(_ json: String) throws -> ClientMessage {
        try JSONDecoder().decode(ClientMessage.self, from: Data(json.utf8))
    }

    @Test func decodesTheNoteRequests() throws {
        guard case .subscribeNotes = try decode(#"{"type":"subscribeNotes"}"#),
              case .getNote("n1", "r") = try decode(#"{"type":"getNote","id":"n1","requestId":"r"}"#),
              case .subscribeChains(true) = try decode(#"{"type":"subscribeChains","noteMembers":true}"#),
              case .subscribeChains(false) = try decode(#"{"type":"subscribeChains"}"#)
        else { Issue.record("a note frame fell through"); return }

        guard case let .searchNotes(query, state, _, from, _, limit, _, _) = try decode(
            #"{"type":"searchNotes","query":"q","state":"all","targetDateFrom":"2026-01-01","limit":5}"#)
        else { Issue.record("expected .searchNotes"); return }
        #expect([query, state, from] == ["q", "all", "2026-01-01"])
        #expect(limit == 5)

        guard case let .createNote(created, _) = try decode(#"{"type":"createNote","title":"T","body":"B"}"#)
        else { Issue.record("expected .createNote"); return }
        #expect(created == NoteFields(title: "T", body: "B"))

        let update = #"{"type":"updateNote","id":"n1","revision":4,"title":"T","body":"B","state":"archived","targetDate":null,"projectCwd":null,"beadsIssueId":null,"chainId":"c1"}"#
        guard case let .updateNote("n1", 4, fields, _) = try decode(update)
        else { Issue.record("expected .updateNote"); return }
        #expect(fields == NoteFields(title: "T", body: "B", chainId: "c1", state: .archived))
        #expect(throws: DecodingError.self) {
            try decode(update.replacingOccurrences(of: #""targetDate":null,"#, with: ""))
        }
    }

    @Test func aConflictEncodesTheCurrentNoteWithItsNulls() throws {
        let note = Note(id: "n1", title: "T", body: "", revision: 2)
        let json = ServerMessage.noteResult(requestId: "r", op: "update", error: "note-conflict",
                                            currentNote: note).jsonString()
        let object = try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        #expect(object["ok"] as? Bool == false)
        #expect(object["note"] == nil)
        let current = try #require(object["currentNote"] as? [String: Any])
        #expect(current["targetDate"] is NSNull)
        #expect(current["revision"] as? Int == 2)
    }
}
