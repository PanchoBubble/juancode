import Foundation
import Testing
@testable import JuancodeCore

/// Chain notes share one file with the sidecar (chain-notes.ts): the app must read
/// its lines, append in the same shape, and refuse ids that leave the directory.
@Suite struct ChainNotesTests {
    @Test func readsSidecarLinesAndAppendsInTheSameShape() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("notes-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let id = "c0ffee00-1111-2222-3333-444455556666"
        // Exactly what the sidecar writes, plus a torn line.
        let sidecar = #"{"author":"sess-1","kind":"summary","text":"half done","authorName":"worker","at":5}"#
            + "\n{\"broken\"\n"
        try sidecar.write(to: ChainNotes.file(chainId: id, in: dir)!, atomically: true, encoding: .utf8)

        try ChainNotes.append(chainId: id, text: "  check the flaky test  ", in: dir)
        let notes = ChainNotes.read(chainId: id, in: dir)
        #expect(notes.map(\.text) == ["half done", "check the flaky test"])
        #expect(notes[0].isSummary && notes[0].authorName == "worker")
        #expect(notes[1].byYou && notes[1].kind == "note" && notes[1].at > 0)
    }

    @Test func refusesIdsThatLeaveTheDirectory() {
        #expect(ChainNotes.file(chainId: "../x") == nil)
        #expect(ChainNotes.file(chainId: ".hidden") == nil)
        #expect(ChainNotes.file(chainId: "a/b") == nil)
        #expect(ChainNotes.file(chainId: "ok-id_1.2") != nil)
    }

    /// lrb3.2's attachments: sidecar lines carrying them still decode, and ours round-trip.
    @Test func attachmentsDecodeAndRoundTrip() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("notes-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let id = "chain-att"
        let line = #"{"at":1,"author":"s","kind":"handoff","text":"t","attachments":[{"kind":"file","ref":"a.swift"}]}"# + "\n"
        try line.write(to: ChainNotes.file(chainId: id, in: dir)!, atomically: true, encoding: .utf8)
        try ChainNotes.append(chainId: id, text: "mine", attachments: [ChainNoteAttachment(kind: "ticket", ref: "x-1")], in: dir)
        let notes = ChainNotes.read(chainId: id, in: dir)
        #expect(notes.map(\.attachments) == [[ChainNoteAttachment(kind: "file", ref: "a.swift")],
                                               [ChainNoteAttachment(kind: "ticket", ref: "x-1")]])
    }

    /// Removal is an appended line: old notes need no id, undo brings the note back, and
    /// every original line stays in the file.
    @Test func removingAndUndoingOnlyAppend() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("notes-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = ChainNotes.file(chainId: "c", in: dir)!
        let old = #"{"at":1,"author":"s","kind":"summary","text":"old headline"}"# + "\n"
            + #"{"at":2,"author":"s","kind":"summary","text":"new headline"}"# + "\n"
        try old.write(to: file, atomically: true, encoding: .utf8)
        let headline = ChainNotes.read(chainId: "c", in: dir)[1]

        try ChainNotes.setRemoved(true, note: headline, chainId: "c", in: dir)
        try ChainNotes.append(chainId: "c", text: "written meanwhile", in: dir)
        #expect(ChainNotes.read(chainId: "c", in: dir).map(\.text) == ["old headline", "written meanwhile"])

        try ChainNotes.setRemoved(false, note: headline, chainId: "c", in: dir)
        #expect(ChainNotes.read(chainId: "c", in: dir).map(\.text) == ["old headline", "new headline", "written meanwhile"])
        #expect(try String(contentsOf: file, encoding: .utf8).hasPrefix(old))
    }

    /// The same fixture and hash are in chain-notes.test.ts: the sidecar must find the note we removed.
    @Test func noteIdMatchesTheSidecar() {
        let note = ChainNote(at: 1765800000000, author: "sess-1", kind: "note", text: "línea 1\n“two” 🧵")
        #expect(note.id == "bd2c9c7789824386c71caafe279956cff05845455a29b265008085ac0cfe410a")
    }
}

/// Where "chat about this note" goes: the design's five writer cases.
@Suite struct ChainNoteTargetTests {
    private func meta(_ id: String, at: Int = 1) -> SessionMeta {
        SessionMeta(id: id, provider: .codex, cwd: "/p", title: id, status: .exited, exitCode: 0, createdAt: at,
                    updatedAt: at, cliSessionId: nil, skipPermissions: false, worktreePath: nil, usage: nil)
    }

    private func target(_ author: String, members: [ChainMember] = [], sessions: [SessionMeta],
                        next: [String: String] = [:]) -> ChainNoteTarget {
        ChainNoteTarget.resolve(ChainNote(at: 1, author: author, kind: "note", text: "t"),
                                chain: Chain(slug: "c", members: members),
                                session: { id in sessions.first { $0.id == id } }, successor: { next[$0] })
    }

    @Test func writerThenTheEndOfItsHandoverLine() {
        #expect(target("a", sessions: [meta("a")]) == .writer("a"))
        #expect(target("a", sessions: [meta("a"), meta("b"), meta("c")], next: ["a": "b", "b": "c"]) == .successor("c"))
        // A deleted session in the line, or at its end, is passed over; a cycle ends.
        #expect(target("a", sessions: [meta("a"), meta("c")], next: ["a": "b", "b": "c"]) == .successor("c"))
        #expect(target("a", sessions: [meta("a"), meta("b")], next: ["a": "b", "b": "gone"]) == .successor("b"))
        #expect(target("a", sessions: [meta("a"), meta("b")], next: ["a": "b", "b": "a"]) == .successor("b"))
    }

    @Test func deletedWriterGetsANewSessionUnlessSomeoneTookOver() {
        #expect(target("gone", sessions: [meta("other")]) == .newSession)
        #expect(target("gone", sessions: [meta("b")], next: ["gone": "b"]) == .successor("b"))
    }

    @Test func yourNoteGoesToTheOrchestratorOrTheNewestSession() {
        let lead = ChainMember(kind: .session, ref: "lead", role: "orchestrator")
        let w1 = ChainMember(kind: .session, ref: "w1"), w2 = ChainMember(kind: .session, ref: "w2")
        let all = [meta("lead"), meta("lead2", at: 2), meta("w1", at: 9), meta("w2", at: 5)]
        #expect(target("you", members: [w1, lead], sessions: all) == .orchestrator("lead"))
        #expect(target("you", members: [w1, lead], sessions: all, next: ["lead": "lead2"]) == .orchestrator("lead2"))
        #expect(target("you", members: [w1, w2], sessions: all) == .newestMember("w1"))
        #expect(target("you", members: [lead], sessions: []) == .newSession)
    }
}
