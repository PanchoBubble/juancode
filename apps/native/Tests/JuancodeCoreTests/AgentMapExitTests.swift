import Foundation
import Testing
@testable import JuancodeCore

/// The exit lifecycle's owner rules (juancode-l4im.8): nothing hides an open question or an
/// unacknowledged failure, archive and restore keep the seat and the record, and nothing is
/// archived without the owner.
@Suite struct AgentMapExitTests {
    private func meta(_ id: String, _ status: SessionStatus = .exited, exit: Int? = 0,
                      delivery: String? = nil, archived: Bool = false, at: Int = 1) -> SessionMeta {
        var m = SessionMeta(id: id, provider: .claude, cwd: "/tmp", title: id, status: status, exitCode: exit,
                            createdAt: at, updatedAt: at, cliSessionId: "cli-\(id)", skipPermissions: false,
                            worktreePath: nil, usage: nil,
                            promptDelivery: delivery.flatMap { try? JSONDecoder().decode(PromptDelivery.self, from: Data(#"{"state":"\#($0)","at":1}"#.utf8)) })
        m.archived = archived
        return m
    }

    private func map(_ rows: [SessionMeta], askers: Set<String> = [], acks: Set<String> = []) -> AgentMap {
        AgentMap.build(sessions: rows, activities: [:], chains: ChainBook(), handoffs: [], trackedPrs: [],
                       questionAskers: askers, acknowledgedFailures: acks)
    }

    @Test func archiveIsRefusedForAnOpenQuestionAndAnUnacknowledgedFailure() {
        // A question outlives its process, and even an acknowledged crash.
        #expect(MapExit.archiveRefusal(meta("q"), openQuestion: true, failureAcknowledged: false) == .openQuestion)
        #expect(MapExit.archiveRefusal(meta("q", exit: 1), openQuestion: true, failureAcknowledged: true) == .openQuestion)
        #expect(MapExit.archiveRefusal(meta("q", .running, exit: nil), openQuestion: true, failureAcknowledged: false) == .openQuestion)
        // An abnormal exit or a refused prompt, until the owner acknowledges it.
        #expect(MapExit.archiveRefusal(meta("f", exit: 1), openQuestion: false, failureAcknowledged: false) == .unacknowledgedFailure)
        #expect(MapExit.archiveRefusal(meta("f", .running, exit: nil, delivery: "refused"), openQuestion: false,
                                       failureAcknowledged: false) == .unacknowledgedFailure)
        #expect(MapExit.archiveRefusal(meta("f", exit: 1), openQuestion: false, failureAcknowledged: true) == nil)
        #expect(MapExit.archiveRefusal(meta("ok"), openQuestion: false, failureAcknowledged: false) == nil)

        // Both stay full size under Needs you in History, never offered as settled.
        let rows = [meta("q"), meta("f", exit: 1), meta("ok")]
        let m = map(rows, askers: ["q"])
        let h = MapHistory(hollow: "", map: m, nav: MapNavigation(m), sessions: rows, chains: ChainBook())
        #expect(Set(h.needsYou.map(\.id)) == ["q", "f"])
        #expect(h.settled.map(\.id) == ["ok"])
        // Finished loose work leaves the field for History (juancode-l4im.28); the question stays.
        #expect((m.sessions + m.hidden).filter { MapExit.settled($0.status) }.map(\.id) == ["ok"])
        #expect(m.sessions.map(\.id) == ["q"])
    }

    @Test func anAcknowledgementLastsOnlyWhileItsFailureDoes() {
        let acked = map([meta("f", exit: 1)], acks: ["f"])
        #expect(acked.hidden.first?.status == MapStatus(state: .exited, processGone: true))
        // Still failed, or not loaded: kept. Retried and healthy: dropped, so a new failure needs a new one.
        #expect(MapExit.standingAcknowledgements(["f", "gone"], sessions: [meta("f", exit: 1)]) == ["f", "gone"])
        #expect(MapExit.standingAcknowledgements(["f"], sessions: [meta("f", .running, exit: nil)]).isEmpty)
    }

    @Test func archiveThenRestoreKeepsTheSeatAndTheRecord() {
        let rows = ["a", "b", "c"].enumerated().map { meta($1, .running, exit: nil, at: $0 + 1) }
        func seats(_ m: AgentMap, _ prior: PebbleSeats) -> PebbleLayoutResult {
            PebbleLayout.layout(m.unchained.map { PebbleNode(id: $0.seatKey) }, seats: prior)
        }
        func seat(_ r: PebbleLayoutResult, _ id: String) -> Int? { r.pebbles.first { $0.id == id }?.seat }

        let before = seats(map(rows), PebbleSeats())
        // Archive is the row's flag only: the pebble goes, everything else on the row stays.
        var archived = rows
        archived[1].archived = true
        let hidden = map(archived)
        #expect(!hidden.sessions.contains { $0.id == "b" })
        let during = seats(hidden, before.seats)
        #expect(seat(during, "c") == seat(before, "c"))  // nobody shifts into the kept seat
        let h = MapHistory(hollow: "", map: hidden, nav: MapNavigation(hidden), sessions: archived, chains: ChainBook())
        #expect(h.archived.map(\.id) == ["b"])
        var restoredRow = archived[1]
        restoredRow.archived = false
        #expect(restoredRow == rows[1])  // transcript id, exit, title: the record is untouched

        let after = seats(map(rows), during.seats)
        for id in ["a", "b", "c"] { #expect(seat(after, id) == seat(before, id)) }
        #expect(after.pebbles == before.pebbles)
    }

    @Test func nothingIsArchivedWithoutAnOwnerAction() {
        // Exit, time and acknowledgement settle a session; none of them archives it.
        let rows = [meta("clean"), meta("crashed", exit: 1), meta("long-gone", at: 0)]
        let m = map(rows, acks: ["crashed"])
        #expect(Set(m.hidden.map(\.id)) == ["clean", "crashed", "long-gone"])
        #expect(m.hidden.allSatisfy { MapExit.settled($0.status) })
        let h = MapHistory(hollow: "", map: m, nav: MapNavigation(m), sessions: rows, chains: ChainBook())
        #expect(h.archived.isEmpty)
        #expect(h.settled.count == 3)
        #expect(rows.allSatisfy { !$0.archived })
    }
}
