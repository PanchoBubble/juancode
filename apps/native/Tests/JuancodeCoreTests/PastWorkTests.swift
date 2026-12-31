import Foundation
import Testing
@testable import JuancodeCore
import JuancodeWire

@Suite struct PastWorkTests {
    private func session(_ id: String, _ state: MapState, gone: Bool = false, predecessors: [String] = []) -> MapSession {
        MapSession(id: id, seatKey: id, title: id, status: MapStatus(state: state, processGone: gone),
                   predecessors: predecessors, children: [], subchains: [])
    }

    /// A resting card stays Active for 24h; a working or asking one however old it is.
    @Test func lanes() {
        let idle = DenseMapList.Card(id: "a", title: "a", sessions: [session("a", .done)])
        let exited = DenseMapList.Card(id: "e", title: "e", sessions: [session("e", .exited, gone: true)])
        let mixed = DenseMapList.Card(id: "b", title: "b", sessions: [session("b", .done), session("c", .working)])
        let day = WorkLane.restsAfterMs, now = 10 * day
        func lane(_ card: DenseMapList.Card, age: Int, needsYou: Bool = false) -> WorkLane {
            WorkLane.of(card, needsYou: needsYou, lastActivity: now - age, now: now)
        }
        for card in [idle, exited] {
            #expect(lane(card, age: day) == .active)
            #expect(lane(card, age: day + 1) == .past)
        }
        #expect(lane(mixed, age: 3 * day) == .active)
        #expect(lane(idle, age: 3 * day, needsYou: true) == .needsYou)
    }

    /// Opening an old unseen card must not move it under the owner's pointer: it rests 24h from the open.
    @Test func openingUnseenWorkRestartsItsRest() throws {
        let day = WorkLane.restsAfterMs, done = 10 * day, now = done + 3 * day
        let card = DenseMapList.Card(id: "session:a", title: "a", sessions: [session("a", .done)])
        func lane(_ opened: OpenedSessions, at time: Int) -> WorkLane {
            WorkLane.of(card, needsYou: false, lastActivity: max(done, opened.restsFrom("a")), now: time,
                        unseen: opened.isUnseen("a", lastActivity: done))
        }
        // A record saved before `rested` existed still decodes.
        var opened = try JSONDecoder().decode(OpenedSessions.self, from: Data(#"{"since":0,"at":{}}"#.utf8))
        opened.open(["a"], at: now) { _ in done }
        #expect(lane(opened, at: now) == .active)
        opened.open(["a"], at: now + day) { _ in done } // seen by now: no new rest
        opened.seeAll(at: now + 1)
        #expect(lane(opened, at: now + day) == .active)
        #expect(lane(opened, at: now + day + 1) == .past)
        // Opening work already seen does not pull it back from Past work.
        var seen = OpenedSessions(since: done)
        seen.open(["a"], at: now) { _ in done }
        #expect(lane(seen, at: now) == .past)
    }

    /// Finished work the owner has not opened stays Active at any age, unless they moved it themselves.
    @Test func unseenWorkStaysActive() throws {
        let suite = "opened-sessions-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let day = WorkLane.restsAfterMs, done = 10 * day, now = done + 3 * day
        let card = DenseMapList.Card(id: "session:a", title: "a", sessions: [session("a", .done)])
        func lane(_ opened: OpenedSessions, move: LaneMove? = nil) -> WorkLane {
            WorkLane.of(card, needsYou: false, lastActivity: done, now: now,
                        unseen: opened.isUnseen("a", lastActivity: done), move: move)
        }
        var opened = OpenedSessions.load(from: defaults, now: done - day)
        #expect(lane(opened) == .active)
        #expect(lane(opened, move: LaneMove(card: "session:a", at: done + 1, past: true)) == .past)
        opened.open(["a"], at: done - 1) // looked at while it was still working
        #expect(lane(opened) == .active)
        opened.open(["a"], at: done + 1)
        #expect(lane(opened) == .past)
        opened.save(to: defaults)
        #expect(OpenedSessions.load(from: defaults, now: now) == opened)
        // Work from before tracking began does not come back.
        #expect(lane(OpenedSessions(since: done)) == .past)
    }

    /// Moved by hand: stays in Past work through old questions and a kill's late writes, until something new.
    @Test func movedByHand() {
        let day = WorkLane.restsAfterMs, at = 10 * day, late = at + WorkLane.killSettlesMs
        let idle = DenseMapList.Card(id: "session:a", title: "a", sessions: [session("a", .done)])
        let killed = DenseMapList.Card(id: "session:a", title: "a", sessions: [session("a", .failed, gone: true)])
        let working = DenseMapList.Card(id: "session:a", title: "a", sessions: [session("a", .working)])
        let move = LaneMove(card: "session:a", at: at, past: true)
        func lane(_ card: DenseMapList.Card, recorded: Int = 0, asked: Int? = nil, move: LaneMove = move,
                  now: Int = at + 1) -> WorkLane {
            WorkLane.of(card, needsYou: asked != nil, lastActivity: recorded, now: now, move: move,
                        askedAt: asked, recorded: { _ in recorded })
        }
        #expect(lane(idle, recorded: at - 1) == .past)
        #expect(lane(idle, asked: at - 1) == .past)
        #expect(lane(killed, recorded: late) == .past)
        #expect(lane(killed, recorded: late + 1) == .active)
        #expect(lane(idle, recorded: at + 1) == .active)
        #expect(lane(idle, asked: at + 1) == .needsYou)
        #expect(lane(working) == .active)
        let back = LaneMove(card: "session:a", at: at, past: false)
        #expect(lane(idle, move: back, now: at + day) == .active)
        #expect(lane(idle, move: back, now: at + day + 1) == .past)

        // Kept across a lead handoff, replaced by the next move of the same card.
        let handedOff = DenseMapList.Card(id: "session:b", title: "b", sessions: [session("b", .done, predecessors: ["a"])])
        let stored = LaneMove.decode(LaneMove.encode(LaneMove.recording(idle, past: true, at: at, in: [], chains: ChainBook([]))))
        #expect(LaneMove.of(handedOff, in: stored, chains: ChainBook([])) == move)
        let again = LaneMove.recording(handedOff, past: false, at: late, in: stored, chains: ChainBook([]))
        #expect(again == [LaneMove(card: "session:b", at: late, past: false)])
        // As older versions saved it.
        #expect(LaneMove.decode(#"[{"card":"session:a","at":\#(at),"past":true}]"#) == [move])
    }

    @Test func factsSumTheLineageAndReadTheLeadsContext() {
        func meta(_ id: String, cost: Double, tokens: Int) -> SessionMeta {
            SessionMeta(id: id, provider: .claude, cwd: "/w", title: id, status: .exited, exitCode: 0, createdAt: 1, updatedAt: 1,
                        cliSessionId: nil, skipPermissions: false, worktreePath: nil,
                        usage: SessionUsage(inputTokens: 1, outputTokens: 1, cacheReadTokens: 0, cacheWriteTokens: 0, totalTokens: 2,
                                            costUsd: cost, contextTokens: tokens, contextWindow: 100, model: nil))
        }
        let metas = ["lead": meta("lead", cost: 1, tokens: 52), "old": meta("old", cost: 2, tokens: 99), "w": meta("w", cost: 4, tokens: 10)]
        let card = DenseMapList.Card(id: "c", title: "c", sessions: [session("lead", .done, predecessors: ["old"]), session("w", .done)])
        let facts = WorkFacts(card, metas: metas)
        #expect(facts.sessions == 2 && facts.cost == 7 && facts.contextPercent == 52)
        #expect(WorkFacts(card, metas: [:]).cost == nil)
    }

    @Test func reportSplitsWhatWasDoneFromWhatWasLeft() {
        let report = WorkReport("""
        Notes are in.

        - Modal shows the **whole** log
        - Notes and yours are told apart

        Left open:
        - Search inside the notes

        Skipped the Intel test.

        RESULT
        status: blocked
        changed: 3 files, commit 953a0e8d1
        """)
        #expect(report.did == ["Modal shows the whole log", "Notes and yours are told apart"])
        #expect(report.leftOpen == ["Search inside the notes", "Skipped the Intel test."])
        #expect(report.commit == "953a0e8d1")
        #expect(WorkReport("Fixed the crash.\nIt was a race.").did == ["Fixed the crash.", "It was a race."])
        #expect(WorkReport.endedBlocked("RESULT\nstatus: blocked\n") && !WorkReport.endedBlocked("status: done"))
    }

    @Test func excerptMarksTheMatchLikeTheDaemonsSnippets() {
        let hit = PastWork.excerpt(of: "VOICE", in: "kept the calm voice [v2], cut the intro")
        #expect(hit == "kept the calm [voice] (v2), cut the intro")
        #expect(PastWork.excerpt(of: "music", in: "voice") == nil)
    }

    @Test func periods() {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        let day = 86_400_000, now = Date(timeIntervalSince1970: 20 * 86_400 + 3600)
        #expect([20, 19, 15, 13].map { PastWork.Period.of($0 * day + 5, now: now, calendar: utc) } == [.today, .yesterday, .thisWeek, .earlier])
    }
}
