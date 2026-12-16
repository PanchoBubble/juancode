import Foundation
import Testing
import JuancodeCore
@testable import JuancodePersistence

@Test func completedSuccessorSurvivesMirrorWindowAndReopen() throws {
    let path = NSTemporaryDirectory() + "successor-\(UUID().uuidString).db"
    defer {
        for suffix in ["", "-wal", "-shm"] {
            try? FileManager.default.removeItem(atPath: path + suffix)
        }
    }
    var store: GRDBStore? = try GRDBStore(path: path)
    func row(_ id: String, at: Int) -> SessionMeta {
        SessionMeta(id: id, provider: .codex, cwd: "/fixture", title: id,
                    status: .running, exitCode: nil, createdAt: at, updatedAt: at,
                    cliSessionId: nil, skipPermissions: false, worktreePath: nil, usage: nil)
    }
    let original = row("original", at: 1)
    store!.insert(original)
    var successor = row("successor", at: 2)
    store!.insert(successor)
    successor.successorOf = original.id
    store!.updateMeta(successor)
    successor.status = .exited
    successor.exitCode = 0
    store!.update(successor, scrollback: Array("finished".utf8))
    var filler = row("newer", at: 3)
    filler.status = .exited
    store!.insert(filler)
    store = nil
    store = try GRDBStore(path: path)
    let rows = store!.listRecent(perProject: 1).sessions
    #expect(Set(rows.map(\.id)) == ["original", "successor", "newer"])
    #expect(store!.get(original.id) == original)
    #expect(store!.get(successor.id) == successor)
    let map = AgentMap.build(sessions: rows, activities: [:], chains: ChainBook(),
                             handoffs: [], trackedPrs: [], questionAskers: [])
    #expect(map.sessions.isEmpty)
    #expect(map.hidden.first { $0.id == successor.id }?.predecessors == [original.id])
    store = nil
}
