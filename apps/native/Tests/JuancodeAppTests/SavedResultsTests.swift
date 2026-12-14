import AppKit
import Foundation
import Testing
import JuancodeCore
@testable import JuancodeApp

@MainActor @Suite struct SavedResultsTests {
    private func completion(_ id: String, read: Bool = false) throws -> AttentionItem {
        let meta = SessionMeta(id: id, provider: .codex, cwd: "/project", title: id,
                               status: .exited, exitCode: 0, createdAt: 1, updatedAt: 2,
                               cliSessionId: nil, skipPermissions: false, worktreePath: nil, usage: nil)
        let body: [String: Any] = [
            "id": "result-\(id)", "sessionId": id, "kind": "completion", "createdAt": 1,
            "updatedAt": 2, "acknowledged": read, "resolved": true,
            "result": ["session": try JSONSerialization.jsonObject(with: JSONEncoder().encode(meta)),
                       "messages": [["seq": 1, "role": "assistant", "text": "Saved \(id)"]],
                       "output": "Saved \(id)", "closedAt": 2],
        ]
        return try JSONDecoder().decode(AttentionItem.self, from: JSONSerialization.data(withJSONObject: body))
    }

    @Test func viewingSelectionAndReconnectKeepResultsUntilIndividualAcknowledgment() async throws {
        _ = NSApplication.shared
        let core = FakeOracleCore([])
        let app = AppModel(core: core)
        let first = try completion("solo"), second = try completion("orchestrator")
        let publish = try #require(core.attentionListener.withLock { $0 })
        publish([first, second])
        await Nap.ms(10)
        #expect(app.unreadResultCount == 2)
        #expect(app.sessions.isEmpty)
        app.selection = "solo"
        app.showingAgentMap = true
        let project = app.agentMapProject
        defer { app.agentMapProject = project }
        app.agentMapProject = "/unrelated-project"
        #expect(app.result(id: first.id)?.result?.output == "Saved solo")
        app.hoverOnAgentMap("orchestrator")
        app.focusTerminal()
        #expect(app.unreadResultCount == 2)
        #expect(core.acknowledgedAttention.withLock { $0 }.isEmpty)
        publish(nil)
        await Nap.ms(10)
        #expect(app.unreadResultCount == 2)
        publish([first, second])
        await Nap.ms(10)
        #expect(app.unreadResultCount == 2)
        try await app.markResultRead(id: first.id)
        #expect(core.acknowledgedAttention.withLock { $0 } == [first.id])
        publish([try completion("solo", read: true), second])
        await Nap.ms(10)
        #expect(app.unreadResults.map(\.id) == [second.id])
        #expect(app.result(id: first.id)?.result?.output == "Saved solo")
    }
}
