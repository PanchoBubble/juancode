import Foundation
import Testing
@testable import JuancodeCore

/// A chain as the daemon sends it, member role included (juancode-8oa5.7). Swift Testing so
/// it runs without XCTest.
@Suite struct ChainDecodeTests {
    @Test func storedSessionUpdatesAreNotReplyableQuestions() {
        var handoff = ChainHandoff(id: "notice", chainSlug: "chain", source: .session("worker"),
                                   target: .human, summary: """
                                   Result of session worker (idle) for parent, which is no longer running (exited or asleep), so no agent received it:
                                   RESULT
                                   status: done
                                   """)
        #expect(handoff.sessionUpdate == "RESULT\nstatus: done")
        #expect(!handoff.isQuestion)

        handoff.summary = """
        Result of session worker (waiting_input) for parent, which is no longer running (exited or asleep), so no agent received it:
        Which option?
        """
        #expect(handoff.isQuestion)
        #expect(handoff.questionText == "Which option?")

        handoff.summary = "❓ Which option?\n1. Continue (recommended)\nBlocked: next step"
        #expect(handoff.sessionUpdate == nil)
        #expect(handoff.isQuestion)
        #expect(handoff.questionOptions == ["Continue"])
    }

    @Test func theBookKeepsItsOpenQuestionsThroughEveryFrame() {
        func ask(_ id: String, at: Int, from: ChainHandoffOwner = .session("w")) -> ChainHandoff {
            ChainHandoff(id: id, chainSlug: "c", source: from, target: .human,
                         summary: "❓ \(id)?", createdAt: at)
        }
        let notice = ChainHandoff(id: "n", chainSlug: "c", source: .session("w"), target: .human, summary: """
            Result of session w (idle) for p, which is no longer running (exited or asleep), so no agent received it:
            done
            """, createdAt: 0)
        var book = ChainHandoffBook([ask("b", at: 2), notice, ask("a", at: 1), ask("h", at: 3, from: .human)])
        #expect(book.openQuestions.map(\.id) == ["a", "b"])

        var answered = ask("a", at: 1)
        answered.state = .closed
        book.upsert(answered)
        book.upsert(ask("c", at: 5))
        #expect(book.openQuestions.map(\.id) == ["b", "c"])

        book.replace(with: [])
        #expect(book.openQuestions.isEmpty)
    }

    @Test func aChainDecodesTheDaemonsShape() throws {
        let json = #"""
        {"slug":"auth-rewrite","state":"inactive","createdAt":1,"closedAt":2,
         "members":[{"kind":"tracked_pr","ref":"/repo#7","addedAt":3},
                    {"kind":"beads","ref":"juancode-dbo.1","title":"Chains core","url":"u","addedAt":4,"role":"tester"},
                    {"kind":"session","ref":"s-1","addedAt":5,"role":"implementer","ticket":"juancode-irrp"}]}
        """#
        let chain = try JSONDecoder().decode(Chain.self, from: Data(json.utf8))
        #expect(chain.state == .inactive)
        #expect(chain.closedAt == 2)
        #expect(chain.members.map(\.kind) == [.trackedPr, .beads, .session])
        #expect(chain.members[1].title == "Chains core")
        #expect(chain.members[0].title == nil)
        #expect(chain.members[1].role == "tester")
        #expect(chain.members[0].role == nil)
        #expect(chain.members[2].ticket == "juancode-irrp")
        #expect(chain.members[1].ticket == nil)
        #expect(chain.parent == nil, "a top-level chain")
        #expect(chain.epic == nil, "an older frame without the key decodes with no epic")
        #expect(chain.pinnedAt == nil && chain.brief == nil, "an older frame: unpinned, no brief")
        let nested = try JSONDecoder().decode(Chain.self, from: Data(
            #"{"slug":"sub","state":"active","createdAt":1,"closedAt":null,"members":[],"parent":"auth-rewrite"}"#.utf8))
        #expect(nested.parent == "auth-rewrite")
        let looped = try JSONDecoder().decode(Chain.self, from: Data(
            #"{"slug":"loop","state":"active","createdAt":1,"closedAt":null,"members":[],"epic":"juancode-gxoe"}"#.utf8))
        #expect(looped.epic == "juancode-gxoe")
        let roundTrip = try JSONDecoder().decode(Chain.self, from: JSONEncoder().encode(looped))
        #expect(roundTrip.epic == "juancode-gxoe")
        let pinned = try JSONDecoder().decode(Chain.self, from: Data(
            #"{"slug":"p","name":"Auth","state":"active","createdAt":1,"closedAt":null,"members":[],"pinnedAt":42,"brief":"Rotate keys"}"#.utf8))
        #expect(pinned.pinnedAt == 42 && pinned.brief == "Rotate keys" && pinned.name == "Auth")
        let pinnedTrip = try JSONDecoder().decode(Chain.self, from: JSONEncoder().encode(pinned))
        #expect(pinnedTrip == pinned)
        #expect(ChainBook([chain, nested]).children(of: "auth-rewrite").map(\.slug) == ["sub"])
    }

    @Test func numberedListInsideAQuestionIsNotAnOption() {
        let h = ChainHandoff(id: "h", chainSlug: "c", source: .session("s"), target: .human,
                             summary: "❓ Given these:\n1. a\n2. b\nwhich?\n1. Go (recommended)\n2. Stop\nBlocked: x", createdAt: 1)
        #expect(h.questionOptions == ["Go", "Stop"])
    }
}
