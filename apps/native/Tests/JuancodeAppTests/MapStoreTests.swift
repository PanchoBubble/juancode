import Foundation
import Observation
import os
import Testing
import JuancodeCore
import JuancodeWire
@testable import JuancodeApp

/// The map model (juancode-m3mt.19) rebuilds once per main-queue turn, not once per input change.
@MainActor @Suite struct MapStoreTests {
    @MainActor @Observable final class Source {
        var sessions: [SessionMeta] = []
        var activities: [String: SessionActivity] = [:]
        var live: Set<String> = []
    }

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
                            handoffs: [], trackedPrs: [], questionAskers: []), [], [])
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
                                   handoffs: [], trackedPrs: [], questionAskers: []), [], [])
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

    @Test func openSessionCountIgnoresActivityOnlyRebuilds() async {
        let source = Source()
        source.activities = ["a": .idle, "b": .idle]
        source.live = ["a", "b"]
        let sessions = [
            SessionMeta(id: "a", provider: .claude, cwd: "/repo-a", title: "a", status: .running,
                        exitCode: nil, createdAt: 1, updatedAt: 1, cliSessionId: nil,
                        skipPermissions: false, worktreePath: nil, usage: nil),
            SessionMeta(id: "b", provider: .claude, cwd: "/repo-b", title: "b", status: .running,
                        exitCode: nil, createdAt: 2, updatedAt: 2, cliSessionId: nil,
                        skipPermissions: false, worktreePath: nil, usage: nil),
        ]
        let store = MapStore { [weak source] in
            guard let source else { return nil }
            let map = AgentMap.build(sessions: sessions, activities: source.activities,
                                     chains: ChainBook([]), handoffs: [], trackedPrs: [], questionAskers: [])
            let groups = MapProjects.groups(map) { id in id == "a" ? "/repo-a" : "/repo-b" }
            return (map, groups, source.live)
        }
        #expect(store.openSessionCount(project: nil, origin: nil) == 2)
        #expect(store.openSessionCount(project: "/repo-a", origin: nil) == 1)

        let invalidated = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = store.openSessionCount(project: "/repo-a", origin: nil)
        } onChange: {
            invalidated.withLock { $0 = true }
        }
        source.activities["b"] = .busy
        await nextTurn()
        #expect(store.builds == 2)
        #expect(!invalidated.withLock { $0 })

        source.live.remove("a")
        await nextTurn()
        #expect(invalidated.withLock { $0 })
        #expect(store.openSessionCount(project: "/repo-a", origin: nil) == 0)
        #expect(store.openSessionCount(project: nil, origin: nil) == 1)
    }
}
