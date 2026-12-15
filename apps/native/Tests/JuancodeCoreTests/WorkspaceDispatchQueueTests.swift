import Foundation
import Testing
@testable import JuancodeCore

@Suite struct WorkspaceDispatchQueueTests {
    private func session(_ id: String, project: String = "/p", dispatch: String? = nil) -> SessionMeta {
        var meta = SessionMeta(id: id, provider: .codex, cwd: project, title: id, status: .running,
            exitCode: nil, createdAt: 1, updatedAt: 2, cliSessionId: "cli-\(id)",
            skipPermissions: false, worktreePath: "/checkout", usage: nil)
        meta.dispatchId = dispatch
        return meta
    }
    private var book: ChainBook {
        ChainBook([Chain(slug: "chain", members: [.init(kind: .session, ref: "lead")])])
    }
    private func status(_ outcome: String = "queued", origin: String? = "cli-lead", ticket: String? = "p-1",
                        result: WorkspaceDispatchStatus.Result? = nil) -> WorkspaceDispatchStatus {
        WorkspaceDispatchStatus(dispatchId: "dispatch", request: .init(project: "/p", ticket: ticket,
            fromSessionId: origin, outcome: outcome, sessionId: nil, at: 1), result: result, session: nil)
    }

    @Test func pendingWorkRequiresExplicitTicketAndUnambiguousDurableOrigin() {
        let sessions = [session("lead"), session("idle")]
        let rows = WorkspaceDispatchQueue.rows([status()], book: book, sessions: sessions)
        #expect(rows.count == 1)
        #expect(rows.first?.key == WorkspaceTicketKey(project: "/p", ticket: "p-1"))
        #expect(rows.first?.chain == "chain")
        #expect(rows.first?.state == .queued)
        #expect(WorkspaceDispatchQueue.rows([], book: book, sessions: sessions).isEmpty)
        for invalid in [status(origin: nil), status(origin: "unknown"), status(ticket: nil), status(ticket: "")] {
            #expect(WorkspaceDispatchQueue.rows([invalid], book: book, sessions: sessions).isEmpty)
        }
        var ambiguous = book
        ambiguous.upsert(Chain(slug: "other", members: [.init(kind: .session, ref: "lead")]))
        #expect(WorkspaceDispatchQueue.rows([status()], book: ambiguous, sessions: sessions).isEmpty)
    }

    @Test func durableResultsAndExactProjectSessionReplacePendingWithoutReplaying() {
        func state(_ value: WorkspaceDispatchStatus, extra: [SessionMeta] = []) -> WorkspaceQueuedTicket.State? {
            WorkspaceDispatchQueue.rows([value], book: book, sessions: [session("lead")] + extra).first?.state
        }
        #expect(state(status(), extra: [session("worker", dispatch: "dispatch")]) == .assigned("worker"))
        #expect(state(status(), extra: [session("worker", project: "/other", dispatch: "dispatch")]) == .queued)
        var confirmed = status()
        confirmed.session = .init(id: "confirmed-worker", cwd: "/p")
        #expect(state(confirmed) == .assigned("confirmed-worker"))
        confirmed.session = .init(id: "foreign-worker", cwd: "/other")
        #expect(state(confirmed) == .queued)
        #expect(state(status(result: .init(ok: false, sessionId: nil, error: "Spawn failed"))) == .failed("Spawn failed"))
        #expect(state(status(result: .init(ok: true, sessionId: "worker", error: nil))) == .started)
        #expect(state(status("rejected")) == .failed("Dispatch rejected"))
        #expect(state(status("started")) == .started)
        // Reloading the same durable snapshots yields the same rows and no duplicate count.
        let rows = WorkspaceDispatchQueue.rows([status(), status()], book: book, sessions: [session("lead")])
        #expect(rows.count == 1)
        #expect(rows == WorkspaceDispatchQueue.rows([status()], book: book, sessions: [session("lead")]))
    }

    @Test func decodesExistingMergedStatusIncludingNullsAndUnknownFields() throws {
        let data = Data(#"[{"dispatchId":"d","request":{"project":"/p","ticket":"p-1","fromSessionId":"lead","outcome":"queued","sessionId":null,"at":12,"prompt":"not parsed"},"result":null,"session":null}]"#.utf8)
        let statuses = try JSONDecoder().decode([WorkspaceDispatchStatus].self, from: data)
        let row = WorkspaceDispatchQueue.rows(statuses, book: book, sessions: [session("lead")]).first
        #expect(row?.state == .queued)
        #expect(row?.id == "d")
    }
}
