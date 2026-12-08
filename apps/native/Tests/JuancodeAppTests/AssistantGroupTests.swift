import Foundation
import JuancodeCore
import Testing
@testable import JuancodeApp

@Suite struct AssistantGroupTests {
    private func meta(_ id: String, parent: String? = nil, kind: SessionKind = .agent) -> SessionMeta {
        SessionMeta(id: id, provider: .claude, cwd: "/p", title: id, status: .running,
                    exitCode: nil, createdAt: 0, updatedAt: 0, cliSessionId: nil,
                    skipPermissions: false, worktreePath: nil, usage: nil,
                    kind: kind, parentSessionId: parent)
    }

    /// Nested dispatches count toward the chat at the top; editors, strays and cycles don't.
    @Test func lineageWalksParentsToTheChat() {
        let sessions = [
            meta("chat"), meta("other"),
            meta("a", parent: "chat"), meta("b", parent: "a"), meta("c", parent: "b"),
            meta("ed", parent: "a", kind: .editor),
            meta("stray", parent: "nobody"),
            meta("x", parent: "y"), meta("y", parent: "x"),
        ]
        let lineage = AssistantLineage(sessions: sessions, chats: ["chat", "other"])
        #expect(lineage.origin == ["a": "chat", "b": "chat", "c": "chat"])
        #expect(Set(lineage.descendants(of: "chat")) == ["a", "b", "c"])
        #expect(lineage.descendants(of: "other").isEmpty)
    }

    @Test func shortAgeBuckets() {
        let now = 10 * 86_400_000
        #expect(shortAge(now - 30_000, now: now) == "now")
        #expect(shortAge(now - 5 * 60_000, now: now) == "5m")
        #expect(shortAge(now - 2 * 3_600_000, now: now) == "2 h")
        #expect(shortAge(now - 30 * 3_600_000, now: now) == "yest.")
        #expect(shortAge(now - 3 * 86_400_000, now: now) == "3 d")
    }
}
