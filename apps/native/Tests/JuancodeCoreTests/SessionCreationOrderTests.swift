import Foundation
import Testing
@testable import JuancodeCore

@Suite struct SessionCreationOrderTests {
    @Test func mixedProvidersKeepCreationOrderWhenStatusAndRecencyChange() {
        func session(_ id: String, _ provider: ProviderId, _ createdAt: Int) -> SessionMeta {
            SessionMeta(id: id, provider: provider, cwd: "/project", title: id,
                        status: .running, exitCode: nil, createdAt: createdAt,
                        updatedAt: createdAt, cliSessionId: nil, skipPermissions: false,
                        worktreePath: nil, usage: nil)
        }
        var metas = [session("claude", .claude, 100), session("codex", .codex, 300),
                     session("opencode", .opencode, 200), session("tie", .claude, 300)]
        let expected = ["codex", "tie", "opencode", "claude"]
        #expect(metas.sorted(by: sessionCreationPrecedes).map(\.id) == expected)
        metas[0].updatedAt = 999
        metas[1].status = .exited
        metas[1].dormant = true
        #expect(metas.reversed().sorted(by: sessionCreationPrecedes).map(\.id) == expected)
    }

    @Test func chatsFollowPinsThenTheDraggedOrderWithNewChatsOnTop() {
        func chat(_ id: String, _ createdAt: Int) -> SessionMeta {
            SessionMeta(id: id, provider: .claude, cwd: "/oracle", title: id,
                        status: .running, exitCode: nil, createdAt: createdAt,
                        updatedAt: createdAt, cliSessionId: nil, skipPermissions: false,
                        worktreePath: nil, usage: nil)
        }
        let chats = [chat("a", 1), chat("b", 2), chat("c", 3), chat("new", 4)]
        let sorted = chats.sorted { chatManualPrecedes($0, $1, pinned: ["b"], order: ["a", "c", "b"]) }
        #expect(sorted.map(\.id) == ["b", "new", "a", "c"])
    }

    @Test func dragDropsOntoTheTargetsSlotInEitherDirection() {
        let ids = ["a", "b", "c", "d"]
        #expect(movedOrder(ids, moving: "a", onto: "c") == ["b", "c", "a", "d"])
        #expect(movedOrder(ids, moving: "d", onto: "b") == ["a", "d", "b", "c"])
        #expect(movedOrder(ids, moving: "a", onto: "a") == ids)
        #expect(movedOrder(ids, moving: "x", onto: "b") == ids)
    }
}
