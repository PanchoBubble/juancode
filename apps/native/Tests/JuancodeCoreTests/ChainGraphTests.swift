import Foundation
import Testing
@testable import JuancodeCore

/// The chain graph (juancode-043.8): connections only where something recorded one,
/// unconnected members grouped apart, and a placement whose cards never overlap.
@Suite struct ChainGraphTests {
    private func session(_ id: String) -> ChainMember { ChainMember(kind: .session, ref: id) }
    private func ref(_ m: ChainMember) -> ChainGraphNodeID { .member(m.memberRef) }

    private func handoff(_ id: String, _ from: ChainHandoffOwner, _ to: ChainHandoffOwner,
                         chain: String = "board-access", issue: String? = nil, at: Int = 1,
                         state: ChainHandoffState = .pending) -> ChainHandoff {
        ChainHandoff(id: id, chainSlug: chain, source: from, target: to, beadsIssue: issue,
                     summary: "step \(id)", createdAt: at, updatedAt: at, state: state)
    }

    @Test func nestedChainHangsOffTheSessionThatDispatchedIt() {
        // juancode-i38u: a child chain is a node; its edge comes from the dispatcher the
        // sub-orchestrator recorded, and only when that dispatcher is a member here.
        let chain = Chain(slug: "loop", members: [session("orch"), session("impl")])
        let graph = ChainGraph.build(chain: chain, handoffs: [], subchains: [
            ChainGraphSubchain(slug: "sub", dispatcher: "orch"),
            ChainGraphSubchain(slug: "stray", dispatcher: "someone-else"),
            ChainGraphSubchain(slug: "unknown", dispatcher: nil),
        ])
        #expect(graph.edges.map(\.id) == ["subchain:sub"])
        #expect(graph.edges.first?.from == ref(session("orch")))
        #expect(graph.edges.first?.to == .chain("sub"))
        #expect(graph.groups.first?.columns == [[ref(session("orch"))], [.chain("sub")]])
        #expect(graph.unconnected == [ref(session("impl")), .chain("stray"), .chain("unknown")])
    }

    @Test func aContextHandoverDrawsOnceCarryingItsHandoffState() {
        // juancode-hd99.9: the lineage comes from the recorded successorOf link; the
        // handoff written for the same pair rides on it instead of drawing twice, and an
        // unrelated handoff between other sessions stays an ordinary handoff.
        let old = session("old"), new = session("new"), other = session("other")
        let chain = Chain(slug: "board-access", members: [old, new, other])
        let graph = ChainGraph.build(
            chain: chain,
            handoffs: [handoff("h1", .session("old"), .session("new"), state: .acknowledged),
                       handoff("h2", .session("new"), .session("other"))],
            links: [ChainGraphLink(from: old.memberRef, to: new.memberRef, kind: .succeeded(nil))])
        let handover = graph.edges.filter { if case .succeeded = $0.kind { return true }; return false }
        #expect(handover.count == 1)
        #expect(handover.first?.handoff?.id == "h1")
        #expect(handover.first?.label == "Context handover · Acknowledged")
        #expect(graph.edges.compactMap { if case let .handoff(h) = $0.kind { return h.id }; return nil } == ["h2"])
    }

    @Test func membershipAloneDrawsNoConnection() {
        // The board-access shape: sessions, a ticket and a PR with no handoff history.
        let chain = Chain(slug: "board-access", members: [
            session("s1"), session("s2"),
            ChainMember(kind: .beads, ref: "luma-12"),
            ChainMember(kind: .trackedPr, ref: "/repo#7"),
        ])
        let graph = ChainGraph.build(chain: chain, handoffs: [])
        #expect(graph.edges.isEmpty)
        #expect(!graph.hasRelationships)
        #expect(graph.unconnected == chain.members.map(ref))
    }

    @Test func handoffsConnectTheirOwnersAndLeaveTheRestUnconnected() {
        let a = session("a"), b = session("b"), c = session("c")
        let ticket = ChainMember(kind: .beads, ref: "juancode-1")
        let chain = Chain(slug: "board-access", members: [a, b, c, ticket])
        let graph = ChainGraph.build(chain: chain, handoffs: [
            handoff("h1", .session("a"), .session("b"), issue: "juancode-1"),
            // Another chain's record never draws here.
            handoff("x", .session("a"), .session("c"), chain: "other"),
        ])
        #expect(graph.groups.count == 1)
        #expect(graph.groups[0].columns == [[ref(a)], [ref(b)], [ref(ticket)]])
        #expect(graph.edges.map(\.id) == ["handoff:h1", "issue:h1"])
        #expect(graph.unconnected == [ref(c)])
    }

    @Test func humanAndOutsideOwnersAreTheirOwnNodes() {
        let a = session("a")
        let chain = Chain(slug: "board-access", members: [a])
        let graph = ChainGraph.build(chain: chain, handoffs: [
            handoff("h1", .human, .session("a")),
            handoff("h2", .session("a"), .session("elsewhere")),
            // A handoff naming an issue outside the chain links no ticket node.
            handoff("h3", .session("a"), .human, issue: "not-a-member"),
        ])
        #expect(graph.groups.count == 1)
        let nodes = Set(graph.groups[0].nodes)
        #expect(nodes == [ref(a), .human, .outsideSession("elsewhere")])
        #expect(graph.edges.count == 3)
        #expect(graph.unconnected.isEmpty)
    }

    @Test func onlyQuestionsDrawToTheHuman() {
        let a = session("a")
        let chain = Chain(slug: "board-access", members: [a])
        var note = handoff("n", .session("a"), .human)
        note.summary = "Result of session a (idle) for o, which is no longer running (exited or asleep), so no agent received it:\ndone"
        var question = handoff("q", .session("a"), .human)
        question.summary = "❓ ship it?"
        let graph = ChainGraph.build(chain: chain, handoffs: [note, question])
        #expect(graph.edges.map(\.id) == ["handoff:q"])
    }

    @Test func headFollowsTheOrchestratorsRolloversNotWorkHandedDown() {
        let orch = ChainMember(kind: .session, ref: "o1", role: "orchestrator")
        let impl = ChainMember(kind: .session, ref: "i", role: "implementer")
        let chain = Chain(slug: "c", members: [orch, impl, session("o2")])
        let head = ChainGraph.head(chain: chain, handoffs: [
            handoff("h1", .session("o1"), .session("i"), chain: "c", at: 1),
            handoff("h2", .session("o1"), .session("o2"), chain: "c", at: 2),
            handoff("h3", .session("o2"), .session("o3"), chain: "c", at: 3),
            handoff("loop", .session("o3"), .session("o1"), chain: "c", at: 4),
        ])
        // The cycle back to o1 stops the walk at o3, a successor not (yet) in the chain.
        #expect(head == .outsideSession("o3"))
        #expect(ChainGraph.head(chain: chain, handoffs: [
            handoff("h1", .session("o1"), .session("i"), chain: "c"),
            handoff("h2", .session("o1"), .session("o2"), chain: "c", at: 2),
        ]) == .member(ChainMemberRef(kind: .session, ref: "o2")))
        #expect(ChainGraph.head(chain: Chain(slug: "c", members: [impl]), handoffs: []) == nil)
    }

    @Test func trackingLinksNeedBothEndsInTheChain() {
        let s = session("s"), pr = ChainMember(kind: .trackedPr, ref: "/r#1")
        let chain = Chain(slug: "c", members: [s, pr])
        let graph = ChainGraph.build(chain: chain, handoffs: [], links: [
            ChainGraphLink(from: s.memberRef, to: pr.memberRef, kind: .watchesPr),
            ChainGraphLink(from: s.memberRef, to: pr.memberRef, kind: .watchesPr),
            ChainGraphLink(from: ChainMemberRef(kind: .session, ref: "gone"), to: pr.memberRef, kind: .watchesPr),
        ])
        #expect(graph.edges.count == 1)
        #expect(graph.edges[0].kind == .watchesPr)
        #expect(graph.groups[0].columns == [[ref(s)], [ref(pr)]])
    }

    @Test func aHandoffBackToAnEarlierOwnerStillDrawsWithoutLoopingTheLayout() {
        let a = session("a"), b = session("b")
        let chain = Chain(slug: "c", members: [a, b])
        let graph = ChainGraph.build(chain: chain, handoffs: [
            handoff("h1", .session("a"), .session("b"), chain: "c", at: 1, state: .closed),
            handoff("h2", .session("b"), .session("a"), chain: "c", at: 2),
            handoff("h3", .session("a"), .session("a"), chain: "c", at: 3),
        ])
        #expect(graph.edges.count == 3)
        #expect(graph.groups[0].columns == [[ref(a)], [ref(b)]])
        #expect(graph.edges.filter(\.isOpen).map(\.id) == ["handoff:h2", "handoff:h3"])
    }

    @Test func topToBottomKeepsAHandoffOnItsSourcesRowAndStepsDispatchesDown() {
        let a = session("a"), b = session("b"), c = session("c"), d = session("d")
        let chain = Chain(slug: "c", members: [a, d, c, b])
        let dispatch = ChainGraphLink(from: a.memberRef, to: d.memberRef, kind: .dispatched)
        let graph = ChainGraph.build(chain: chain, handoffs: [
            handoff("h1", .session("a"), .session("b"), chain: "c", at: 1),
            handoff("h2", .session("b"), .session("c"), chain: "c", at: 2),
        ], links: [dispatch], handoffsShareRank: true)
        // a → b → c read sideways in that order despite join order; d drops a row.
        #expect(graph.groups[0].columns == [[ref(a), ref(b), ref(c)], [ref(d)]])
        let m = ChainGraphMetrics()
        let place = ChainGraphPlacement.place(graph, metrics: m, width: 1000, vertical: true)
        let fa = place.nodes[ref(a)]!, fb = place.nodes[ref(b)]!, fc = place.nodes[ref(c)]!
        #expect(fa.maxX < fb.minX && fb.maxX < fc.minX)
        #expect(fa.minY == fc.minY)
        let firstLane = place.sameRowEdgeY["handoff:h1"]!
        let secondLane = place.sameRowEdgeY["handoff:h2"]!
        #expect(fa.maxY < firstLane && firstLane < secondLane)
        #expect(secondLane < place.nodes[ref(d)]!.minY)
    }

    @Test func dispatchFanOutLeavesRoomForSiblingCardsAndReturnHandoffs() {
        let parent = session("parent"), a = session("a"), b = session("b"), c = session("c")
        let chain = Chain(slug: "c", members: [parent, a, b, c])
        let graph = ChainGraph.build(chain: chain, handoffs: [
            handoff("h1", .session("a"), .human, chain: "c"),
            handoff("h2", .session("b"), .human, chain: "c"),
            handoff("h3", .session("c"), .human, chain: "c"),
        ], links: [a, b, c].map {
            ChainGraphLink(from: parent.memberRef, to: $0.memberRef, kind: .dispatched)
        }, handoffsShareRank: true)
        let place = ChainGraphPlacement.place(graph, metrics: ChainGraphMetrics(), width: 1000, vertical: true)
        let row = graph.groups[0].columns[1].map { place.nodes[$0]! }
        #expect(row.count == 4)
        for (left, right) in zip(row, row.dropFirst()) {
            #expect(left.maxX < right.minX && left.minY == right.minY)
        }
        let lanes = Set(place.sameRowEdgeY.values)
        #expect(lanes.count == 3)
        for y in lanes {
            #expect(y > row[0].maxY && y < place.boxes[0].frame.maxY)
        }
    }

    @Test func placementKeepsCardsApartAndWrapsUnconnectedToTheWidth() {
        let members = (0..<5).map { session("s\($0)") }
        let chain = Chain(slug: "c", members: members)
        let graph = ChainGraph.build(chain: chain, handoffs: [
            handoff("h", .session("s0"), .session("s1"), chain: "c"),
        ])
        let m = ChainGraphMetrics()
        let narrow = ChainGraphPlacement.place(graph, metrics: m, width: m.card.width + 2 * m.groupPadding)
        let frames = Array(narrow.nodes.values)
        #expect(frames.count == 5)
        for i in frames.indices {
            for j in frames.indices where j > i { #expect(!frames[i].intersects(frames[j])) }
        }
        // Unconnected wrap to one column on a narrow canvas: no wider than the connected group.
        #expect(narrow.boxes.count == 2)
        #expect(narrow.boxes[1].frame.width <= narrow.boxes[0].frame.width)
        let wide = ChainGraphPlacement.place(graph, metrics: m, width: 2000)
        #expect(wide.boxes[1].frame.height < narrow.boxes[1].frame.height)
        for f in wide.nodes.values { #expect(f.maxX <= wide.size.width && f.maxY <= wide.size.height) }
    }

    @Test func handoffsDecodeTheDaemonsShape() throws {
        let json = #"""
        {"id":"h1","chainSlug":"board-access","source":{"kind":"human"},
         "target":{"kind":"session","sessionId":"s1"},"beadsIssue":"juancode-043.1",
         "summary":"Continue","createdAt":1,"updatedAt":2,"state":"acknowledged",
         "successorId":"h2","delivery":"sent"}
        """#
        let h = try JSONDecoder().decode(ChainHandoff.self, from: Data(json.utf8))
        #expect(h.source == .human)
        #expect(h.target == .session("s1"))
        #expect(h.state == .acknowledged && h.delivery == .sent && h.isOpen)
        #expect(h.successorId == "h2" && h.predecessorId == nil)
        let uncertain = try JSONDecoder().decode(ChainHandoff.self, from: Data(json.replacingOccurrences(of: #""delivery":"sent""#, with: #""delivery":"submitting""#).utf8))
        #expect(uncertain.delivery == .submitting)

        // The daemon defaults its stamped fields; so does the reader.
        let bare = try JSONDecoder().decode(ChainHandoff.self, from: Data(#"""
        {"id":"h","chainSlug":"c","source":{"kind":"human"},"target":{"kind":"human"},"summary":""}
        """#.utf8))
        #expect(bare.state == .pending && bare.delivery == .notSent && bare.createdAt == 0)
    }

    @Test func theHandoffBookConvergesOnWholeFrames() {
        var book = ChainHandoffBook()
        book.upsert(handoff("b", .human, .human, at: 2))
        book.replace(with: [handoff("a", .human, .human, at: 1), handoff("b", .human, .human, at: 2)])
        book.upsert(handoff("a", .human, .human, at: 1, state: .closed))
        book.upsert(handoff("z", .human, .human, chain: "other"))
        #expect(book.handoffs(in: "board-access").map(\.id) == ["a", "b"])
        #expect(book.handoffs(in: "board-access").first?.state == .closed)
    }
}
