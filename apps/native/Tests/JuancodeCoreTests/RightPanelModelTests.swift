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

    @Test func chainsOrderNeedsYouThenRunningThenInactive() {
        let book = ChainBook([
            Chain(slug: "quiet", members: [member("a", role: "implementer")]),
            Chain(slug: "asks", members: [member("b", role: "implementer")]),
            Chain(slug: "red", members: [member("o/r#1", role: nil, kind: .trackedPr)]),
            Chain(slug: "old", state: .inactive, closedAt: 5),
        ])
        let live = RightPanelLive(handoffs: [question(chain: "asks", from: "b")],
                                  prChecks: ["o/r#1": .failing])
        let panel = chainsPanel(book, live: live)
        #expect(panel.needsYou.map(\.chain.slug) == ["asks", "red"])
        #expect(panel.running.map(\.chain.slug) == ["quiet"])
        #expect(panel.inactive.map(\.chain.slug) == ["old"])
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

    @Test func prGroupsFollowTheDesign() {
        let rows = [pr(1, .mine), pr(2, .reviewRequested, attention: .reviewRequested),
                    pr(3, .mine, checks: .failing, attention: .ciFailing), pr(4, .mine)]
        let result = ViewerPrResult(available: true, rows: rows, viewer: "me")
        let merged = [pr(9, .mine)]
        let all = prPanelGroups(result, slice: .all, decisions: ["o/r#4"], mergedToday: merged)
        #expect(all.decisionNeeded.map(\.pr.number) == [4])
        #expect(all.reviewRequested.map(\.pr.number) == [2])
        #expect(all.mineWaiting.map(\.pr.number) == [3, 1])  // wanting you first
        #expect(all.mergedToday.map(\.pr.number) == [9])

        let review = prPanelGroups(result, slice: .review, mergedToday: merged)
        #expect(review.reviewRequested.map(\.pr.number) == [2])
        #expect(review.mineWaiting.isEmpty && review.mergedToday.isEmpty)
        let needs = prPanelGroups(result, slice: .needsYou, decisions: ["o/r#4"], mergedToday: merged)
        #expect(needs.decisionNeeded.map(\.pr.number) == [4])
        #expect(needs.mineWaiting.map(\.pr.number) == [3] && needs.mergedToday.isEmpty)
    }

    @Test func prScopeFiltersRowsByProjectFolderAndLeavesAllAndEpicUntouched() {
        func repoPr(_ n: Int, repo: String, _ reason: ViewerPrReason,
                    attention: PrAttentionReason? = nil) -> ViewerPr {
            ViewerPr(pr: PullRequest(number: n, title: "t\(n)", url: "u", branch: "b", draft: false,
                                     checks: .passing, author: "me"),
                     repo: repo, reason: reason, attention: attention)
        }
        let folders = ["o/alpha": "/work/alpha", "o/beta": "/work/beta"]
        let rows = [
            repoPr(1, repo: "o/alpha", .mine, attention: .ciFailing),
            repoPr(2, repo: "o/beta", .reviewRequested, attention: .reviewRequested),
            repoPr(3, repo: "o/uncloned", .mine),
            repoPr(4, repo: "o/alpha", .mine),
        ]
        let queue = ViewerPrResult(available: true, rows: rows, viewer: "me", error: "stale")

        let all = scopedViewerPrs(queue, scope: .all) { folders[$0] }
        #expect(all.rows.map(\.pr.number) == [1, 2, 3, 4])

        let epic = scopedViewerPrs(queue, scope: .epic("juancode-gxoe")) { folders[$0] }
        #expect(epic.rows.map(\.pr.number) == [1, 2, 3, 4])

        let alpha = scopedViewerPrs(queue, scope: .project("/work/alpha")) { folders[$0] }
        #expect(alpha.rows.map(\.pr.number) == [1, 4])
        #expect(alpha.available && alpha.viewer == "me" && alpha.error == "stale")
        #expect(viewerPrCount(alpha, slice: .all) == 2)
        #expect(viewerPrCount(alpha, slice: .needsYou) == 1)
        #expect(prPanelGroups(alpha, slice: .all, decisions: ["o/alpha#4"]).decisionNeeded.map(\.pr.number) == [4])

        let other = scopedViewerPrs(queue, scope: .project("/work/gamma")) { folders[$0] }
        #expect(other.rows.isEmpty)

        let merged = [repoPr(9, repo: "o/alpha", .mine), repoPr(10, repo: "o/beta", .mine)]
        #expect(scopedViewerPrRows(merged, scope: .project("/work/alpha")) { folders[$0] }.map(\.pr.number) == [9])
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
        let nums = { (s: PrSort) in prPanelFlat(result, slice: .all, sort: s, decisions: ["o/r#5"]).map(\.pr.number) }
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
        let nums = prPanelFlat(result, slice: .all, sort: .ciFailingFirst).map(\.pr.number)
        #expect(nums == [4, 2, 3, 6, 5, 1])
        #expect(PrSort(rawValue: "ciFailingFirst") == .ciFailingFirst)
    }

    @Test func freshnessStates() {
        let now = Date(timeIntervalSince1970: 10_000)
        #expect(prQueueFreshness(fetchedAt: now, now: now, loading: true, error: "x") == .refreshing)
        #expect(prQueueFreshness(fetchedAt: now.addingTimeInterval(-120), now: now, loading: false, error: nil)
                == .updated(age: 120, stale: false))
        #expect(prQueueFreshness(fetchedAt: now.addingTimeInterval(-840), now: now, loading: false, error: nil)
                == .updated(age: 840, stale: true))
        #expect(prQueueFreshness(fetchedAt: now.addingTimeInterval(-360), now: now, loading: false, error: "no")
                == .failed(age: 360, reason: "no"))
        #expect(prQueueFreshness(fetchedAt: nil, now: now, loading: false, error: nil) == .never)
        #expect(freshnessAgo(30) == "just now" && freshnessAgo(840) == "14m ago")
    }

    @Test func tabCountsAndRedDot() {
        let book = ChainBook([Chain(slug: "asks", members: [member("b", role: "implementer")]),
                              Chain(slug: "quiet")])
        let live = RightPanelLive(handoffs: [question(chain: "asks", from: "b")])
        let rows = [pr(1, .mine), pr(2, .reviewRequested, attention: .reviewRequested)]
        let result = ViewerPrResult(available: true, rows: rows, viewer: "me")
        #expect(rightPanelCounts(book, live: live, prs: result)
                == RightPanelCounts(chains: 1, prs: 1, ciFailing: false))
        // decision on #1 adds a PR; a red PR of mine lights the strip dot
        let red = ViewerPrResult(available: true, rows: [pr(3, .mine, checks: .failing, attention: .ciFailing)])
        #expect(rightPanelCounts(book, live: live, prs: red).ciFailing)
        #expect(rightPanelCounts(book, live: live, prs: result, decisions: ["o/r#1"]).prs == 2)
        // chains with a failing member PR light it too, even when the queue is unavailable
        let failing = RightPanelLive(prChecks: ["o/r#7": .failing])
        let b2 = ChainBook([Chain(slug: "x", members: [member("o/r#7", role: nil, kind: .trackedPr)])])
        #expect(rightPanelCounts(b2, live: failing, prs: ViewerPrResult(available: false)).ciFailing)
    }

    /// A parent cycle must not hang the panel; placement keeps orchestrator above, children below.
    @Test func chainSessionPlaceWalksParentsAndSurvivesCycles() {
        let chain = Chain(slug: "c", members: ["o", "me", "kid", "grandkid", "sib"].map {
            member($0, role: $0 == "o" ? "orchestrator" : "implementer")
        })
        let parents = ["me": "o", "kid": "me", "grandkid": "kid", "sib": "o"]
        let place = chainSessionPlace(chain, session: "me", parents: parents)
        #expect(place.above == ["o"])
        #expect(place.below == ["kid", "grandkid"])
        #expect(place.more == ["sib"])
        let loop = chainSessionPlace(chain, session: "me", parents: ["me": "kid", "kid": "me"])
        #expect(loop.above == ["o", "kid"] && loop.below.isEmpty)
    }
}
