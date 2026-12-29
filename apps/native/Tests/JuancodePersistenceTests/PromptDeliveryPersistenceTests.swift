import Foundation
import Testing
import JuancodeCore
@testable import JuancodePersistence

@Test func promptDeliverySurvivesEveryMirrorWriteAndReopen() throws {
    let path = NSTemporaryDirectory() + "prompt-delivery-\(UUID().uuidString).db"
    defer {
        for suffix in ["", "-wal", "-shm"] {
            try? FileManager.default.removeItem(atPath: path + suffix)
        }
    }
    var store: GRDBStore? = try GRDBStore(path: path)
    var meta = SessionMeta(id: "synthetic", provider: .codex, cwd: "/tmp", title: "Synthetic",
                           status: .running, exitCode: nil, createdAt: 1, updatedAt: 1,
                           cliSessionId: nil, skipPermissions: false, worktreePath: nil, usage: nil)
    func delivery(_ state: String) throws -> PromptDelivery {
        try JSONDecoder().decode(PromptDelivery.self, from: Data(
            "{\"state\":\"\(state)\",\"verified\":false,\"reason\":\"synthetic evidence\",\"at\":42}".utf8))
    }
    meta.successorOf = "predecessor"
    meta.lastActivityAt = 77
    meta.promptDelivery = try delivery("pending")
    store!.insert(meta)
    #expect(store!.get(meta.id)?.promptDelivery == meta.promptDelivery)
    #expect(store!.get(meta.id)?.successorOf == "predecessor")
    meta.promptDelivery = try delivery("submitted")
    store!.updateMeta(meta)
    #expect(store!.list().first?.promptDelivery == meta.promptDelivery)
    #expect(store!.list().first?.successorOf == "predecessor")
    #expect(store!.list().first?.activityAt == 77)
    meta.promptDelivery = try delivery("failed")
    store!.update(meta, scrollback: Array("retained".utf8))
    store = nil
    store = try GRDBStore(path: path)
    #expect(store!.get(meta.id)?.promptDelivery == meta.promptDelivery)
    #expect(store!.get(meta.id)?.successorOf == "predecessor")
    #expect(store!.queryPlan(GRDBStore.listSQL).joined().contains("COVERING INDEX idx_sessions_meta"))
    meta.promptDelivery = nil
    store!.updateMeta(meta)
    #expect(store!.list().first?.promptDelivery == nil)
    store = nil
}

@Test func oldMirrorMigratesWithoutLosingSessions() throws {
    let path = NSTemporaryDirectory() + "prompt-migration-\(UUID().uuidString).db"
    defer {
        for suffix in ["", "-wal", "-shm"] {
            try? FileManager.default.removeItem(atPath: path + suffix)
        }
    }
    var store: GRDBStore? = try GRDBStore(path: path)
    let meta = SessionMeta(id: "legacy", provider: .codex, cwd: "/tmp", title: "Legacy",
                          status: .running, exitCode: nil, createdAt: 1, updatedAt: 1,
                          cliSessionId: nil, skipPermissions: false, worktreePath: nil, usage: nil)
    store!.insert(meta)
    try store!.rawWriteForTesting("DROP INDEX idx_sessions_meta; ALTER TABLE sessions DROP COLUMN prompt_delivery; ALTER TABLE sessions DROP COLUMN successor_of")
    store = nil
    store = try GRDBStore(path: path)
    #expect(store!.get(meta.id) == meta)
    #expect(store!.queryPlan(GRDBStore.listSQL).joined().contains("COVERING INDEX idx_sessions_meta"))
    store = nil
}
