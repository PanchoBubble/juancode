import Foundation
import Observation
import Testing
import JuancodeCore
import JuancodeWire
@testable import JuancodeApp

/// The map model (juancode-m3mt.19) rebuilds once per main-queue turn, not once per input change.
@MainActor @Suite struct MapStoreTests {
    @MainActor @Observable final class Source { var sessions: [SessionMeta] = [] }

    private func meta(_ id: String) -> SessionMeta {
        SessionMeta(id: id, provider: .claude, cwd: "/p", title: id, status: .running,
                    exitCode: nil, createdAt: 0, updatedAt: 0, cliSessionId: nil,
                    skipPermissions: false, worktreePath: nil, usage: nil)
    }

    private func nextTurn() async {
        await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } }
    }

    @Test func terminalRefreshTargetsOnlyTheRequestedSession() {
        let store = MapStore {
            (AgentMap.build(sessions: [], activities: [:], chains: ChainBook([]),
                            handoffs: [], trackedPrs: [], questionAskers: []), [])
        }
        store.refreshTerminal("target")
        store.refreshTerminal("target")
        #expect(store.terminalRefresh["target"] == 2)
        #expect(store.terminalRefresh["other", default: 0] == 0)
        #expect(store.builds == 1)
    }

    @Test func burstOfChangesCoalescesToOneBuild() async {
        let source = Source()
        let store = MapStore { [weak source] in
            guard let source else { return nil }
            return (AgentMap.build(sessions: source.sessions, activities: [:], chains: ChainBook([]),
                                   handoffs: [], trackedPrs: [], questionAskers: []), [])
        }
        #expect(store.builds == 1)
        for i in 0..<50 { source.sessions.append(meta("s\(i)")) }
        await nextTurn()
        #expect(store.builds == 2)
        #expect(store.map.sessions.count == 50)
        // Re-armed: a later change rebuilds again.
        source.sessions.removeAll()
        await nextTurn()
        #expect(store.builds == 3)
        #expect(store.map.sessions.isEmpty)
    }
}
