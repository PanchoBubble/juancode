import Foundation
import Testing
@testable import JuancodeCore

/// The right panel's ordering, progress buckets and counts (juancode-gxoe.4).
@Suite struct RightPanelModelTests {
    private func session(_ id: String, status: SessionStatus = .running) -> SessionMeta {
        SessionMeta(id: id, provider: .claude, cwd: "/tmp", title: id, status: status,
                    exitCode: nil, createdAt: 0, updatedAt: 0, cliSessionId: nil,
                    skipPermissions: false, worktreePath: nil, usage: nil, dormant: false)
    }

    private func member(_ ref: String, role: String?, kind: ChainMemberKind = .session,
                        done: Bool? = nil) -> ChainMember {
        var m = ChainMember(kind: kind, ref: ref, role: role)
        m.done = done
        return m
    }

    private func question(chain: String, from session: String) -> ChainHandoff {
        ChainHandoff(id: "q-\(session)", chainSlug: chain, source: .session(session),
                     target: .human, summary: "❓ ship it?")
    }

    private func pr(_ n: Int, _ reason: ViewerPrReason, checks: PrChecks = .passing,
                    attention: PrAttentionReason? = nil) -> ViewerPr {
        ViewerPr(pr: PullRequest(number: n, title: "t\(n)", url: "u", branch: "b", draft: false,
                                 checks: checks, author: "me"),
                 repo: "o/r", reason: reason, attention: attention)
    }

    @Test func aHandedOverWorkerCountsOnceAsItsSuccessor() {
        var successor = session("new")
        successor.successorOf = "old"
        let chain = Chain(slug: "c", members: [member("old", role: "implementer"),
                                               member("new", role: "implementer")])
        let live = RightPanelLive(sessions: ["old": session("old", status: .exited), "new": successor],
                                  activity: ["new": .busy])
        let row = chainPanelRow(chain, live: live)
        #expect(row.progress.total == 1)
        #expect(row.progress.working == 1)
        #expect(row.build.total == 1)
    }

    @Test func closedQuestionsAndNonQuestionsDoNotNeedYou() {
        var closed = question(chain: "c", from: "a")
        closed.state = .closed
        let notQuestion = ChainHandoff(id: "h", chainSlug: "c", source: .human, target: .session("a"), summary: "go")
        let row = chainPanelRow(Chain(slug: "c", members: [member("a", role: "implementer")]),
                                live: RightPanelLive(handoffs: [closed, notQuestion]))
        #expect(!row.needsYou)
    }

    @Test func progressBucketsAndCaption() {
        let chain = Chain(slug: "c", members: [
            member("orch", role: "orchestrator"),
            member("p", role: "planner", done: true),
            member("i1", role: "implementer"),   // exited -> done
            member("i2", role: "implementer"),   // busy
            member("i3", role: "implementer"),   // waiting_input
            member("t", role: "tester"),         // never heard of
            member("i4", role: "implementer"),   // asked a question
            member("o/r#1", role: nil, kind: .trackedPr),
        ])
        let live = RightPanelLive(
            handoffs: [question(chain: "c", from: "i4")],
            sessions: ["i1": session("i1", status: .exited)],
            activity: ["i2": .busy, "i3": .waitingInput, "orch": .busy])
        let row = chainPanelRow(chain, live: live)
        #expect(row.progress == ChainProgress(done: 2, working: 1, waiting: 2, notStarted: 1))
        #expect(row.progress.caption == "2 of 6 done · 1 working · 2 waiting on you")
        #expect(row.plan == RoleStage(total: 1, done: 1))
        #expect(row.build == RoleStage(total: 4, done: 1))
        #expect(row.test == RoleStage(total: 1, done: 0))
    }

    @Test func unroledChainCountsEverySession() {
        let row = chainPanelRow(Chain(slug: "c", members: [member("a", role: nil), member("b", role: nil)]),
                                live: RightPanelLive(activity: ["a": .busy]))
        #expect(row.progress.caption == "0 of 2 done · 1 working")
        #expect(chainPanelRow(Chain(slug: "e"), live: RightPanelLive()).progress.caption == "no sessions yet")
    }

    @Test func flatSortsPinDecisionsAndOrderNewestFirst() {
        func row(_ n: Int, updated: String?, created: String?, threads: Int) -> ViewerPr {
            var r = pr(n, .mine)
            r.pr.updatedAt = updated; r.pr.createdAt = created; r.pr.unresolvedComments = threads
            return r
        }
        let result = ViewerPrResult(available: true, rows: [
            row(1, updated: "2026-12-01T10:00:00Z", created: "2026-11-01T00:00:00Z", threads: 2),
            row(2, updated: nil, created: "2026-11-20T00:00:00.500Z", threads: 0),
            row(3, updated: "2026-12-08T10:00:00Z", created: "2026-10-01T00:00:00Z", threads: 5),
            row(4, updated: "2026-11-30T10:00:00Z", created: nil, threads: 2),
            row(5, updated: "2026-12-07T10:00:00Z", created: "2026-11-25T00:00:00Z", threads: 9),
        ], viewer: "me")
        let nums = { (s: PrSort) in s.sorted(result.rows, pr: \.pr) { $0.id == "o/r#5" }.map(\.pr.number) }
        #expect(nums(.recentlyUpdated) == [5, 3, 1, 4, 2])  // decision pinned, nil stamp last
        #expect(nums(.recentlyOpened) == [5, 2, 1, 3, 4])   // fractional stamp parses
        #expect(nums(.mostThreads) == [5, 3, 1, 4, 2])      // ties keep queue order
        #expect(PrSort(rawValue: PrSort.mostThreads.rawValue) == .mostThreads)
    }

    @Test func ciFailingFirstOrdersFailingPendingThenRestByUpdated() {
        func row(_ n: Int, _ checks: PrChecks, updated: String?) -> ViewerPr {
            var r = pr(n, .mine, checks: checks)
            r.pr.updatedAt = updated
            return r
        }
        let result = ViewerPrResult(available: true, rows: [
            row(1, .passing, updated: "2026-12-08T10:00:00Z"),
            row(2, .failing, updated: "2026-12-01T10:00:00Z"),
            row(3, .pending, updated: "2026-12-07T10:00:00Z"),
            row(4, .failing, updated: "2026-12-05T10:00:00Z"),
            row(5, .none, updated: "2026-12-09T10:00:00Z"),
            row(6, .pending, updated: nil),
        ], viewer: "me")
        let nums = PrSort.ciFailingFirst.sorted(result.rows, pr: \.pr).map(\.pr.number)
        #expect(nums == [4, 2, 3, 6, 5, 1])
        #expect(PrSort(rawValue: "ciFailingFirst") == .ciFailingFirst)
    }
}
