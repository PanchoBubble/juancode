import Foundation
import Testing
@testable import JuancodeCore

/// The finished-work shelf: settled members of a live chain fold onto their hollow's shelf;
/// an open question or an unacknowledged failure never does. Live pebbles fill their cell.
@Suite struct AgentMapShelfTests {
    private func s(_ id: String, _ state: MapState, gone: Bool = true, children: [MapSession] = []) -> MapSession {
        MapSession(id: id, seatKey: id, title: id, role: nil, status: MapStatus(state: state, processGone: gone),
                   predecessors: [], children: children, subchains: [])
    }

    private func chainMap(_ roots: [MapSession]) -> AgentMap {
        AgentMap(chains: [MapChain(slug: "c", name: "C", roots: roots, subchains: [])], unchained: [], links: [])
    }

    @Test func settledMembersFoldAndOwnerRequestsNeverDo() {
        let lead = s("lead", .working, gone: false, children: [
            s("done", .done), s("exited", .exited), s("asks", .needsYou), s("crashed", .failed),
            s("working", .working, gone: false), s("idle-done", .done, gone: false),
        ])
        let m = chainMap([lead, s("loose-done", .done), s("loose-ask", .needsYou)])
        let (folded, shelves) = MapShelf.fold(m)

        #expect(shelves[.session("lead")]?.sessions.map(\.id) == ["done", "exited"])
        #expect(shelves[.chain("c")]?.sessions.map(\.id) == ["loose-done"])
        #expect(shelves.values.reduce(0) { $0 + $1.count } == 3)
        let left = Set(folded.sessions.map(\.id))
        #expect(left == ["lead", "asks", "crashed", "working", "idle-done", "loose-ask"])
    }

    @Test func anOpenQuestionThatOutlivedItsProcessAndAnUnacknowledgedFailureStay() {
        // Built from real rows: a question on an exited session, and a crash nobody acknowledged.
        func meta(_ id: String, exit: Int) -> SessionMeta {
            SessionMeta(id: id, provider: .claude, cwd: "/tmp", title: id, status: .exited, exitCode: exit,
                        createdAt: 1, updatedAt: 1, cliSessionId: "cli-\(id)", skipPermissions: false,
                        worktreePath: nil, usage: nil, promptDelivery: nil)
        }
        let ask = MapStatus.of(meta("q", exit: 0), activity: nil, openQuestion: true)
        let crash = MapStatus.of(meta("f", exit: 1), activity: nil, openQuestion: false)
        let lead = s("lead", .working, gone: false, children: [
            MapSession(id: "q", seatKey: "q", title: "q", role: nil, status: ask, predecessors: [], children: [], subchains: []),
            MapSession(id: "f", seatKey: "f", title: "f", role: nil, status: crash, predecessors: [], children: [], subchains: []),
        ])
        let (folded, shelves) = MapShelf.fold(chainMap([lead]))
        #expect(shelves.isEmpty)
        #expect(Set(folded.sessions.map(\.id)) == ["lead", "q", "f"])
    }

    @Test func theChainAnchorDispatchersTheSelectionAndOpenShelvesStay() {
        let worker = s("worker", .done, children: [s("kid", .working, gone: false)])
        let m = chainMap([s("first", .done), worker, s("picked", .done), s("later", .exited)])
        let (folded, shelves) = MapShelf.fold(m, keep: ["picked"])
        #expect(Set(folded.sessions.map(\.id)) == ["first", "worker", "kid", "picked"])
        #expect(shelves[.chain("c")]?.sessions.map(\.id) == ["later"])

        // An opened shelf keeps its sessions on the map and still lists them, to fold back.
        let (open, openShelves) = MapShelf.fold(m, expanded: [.chain("c")])
        #expect(open.sessions.count == m.sessions.count)
        #expect(openShelves[.chain("c")]?.expanded == true)
        #expect(openShelves[.chain("c")]?.sessions.map(\.id) == ["picked", "later"])
    }

    @Test func unchainedSessionsNeverFold() {
        let m = AgentMap(chains: [], unchained: [s("d", .working, gone: false, children: [s("x", .done)])], links: [])
        #expect(MapShelf.fold(m).shelves.isEmpty)
    }

    @Test func livePebblesFillTheirCellLeadOverWorker() {
        // A size-5 hollow left with its lead and two workers grows them; a full one cannot.
        let hollow = PebbleCircle(center: .zero, radius: PebbleLayout.hollowRadius(size: 5))
        func seat(_ k: Int) -> PebbleCircle {
            let a = Double(k) * PebbleLayout.goldenAngle * .pi / 180, r = PebbleLayout.seatRadius(k)
            return PebbleCircle(center: CGPoint(x: cos(a) * r, y: sin(a) * r), radius: PebbleLayout.pebble / 2)
        }
        let leadCircle = PebbleCircle(center: .zero, radius: PebbleLayout.dispatcher / 2)
        let roomy = MapShelf.fillScale(hollow: hollow, members: [leadCircle, seat(2), seat(4)])
        #expect(roomy > 1.2)
        let full = PebbleLayout.hollowRadius(size: 13)
        let crowded = MapShelf.fillScale(hollow: PebbleCircle(center: .zero, radius: full),
                                         members: [leadCircle] + (1...13).map(seat))
        #expect(crowded < 1.1)

        for zoom in [0.18, 0.25, 0.5, 1, 2] {
            let lead = MapShelf.cellDiameter(base: PebbleLayout.dispatcher, fill: roomy, zoom: zoom, lead: true)
            let worker = MapShelf.cellDiameter(base: PebbleLayout.pebble, fill: roomy, zoom: zoom, lead: false)
            #expect(lead > worker)
            #expect(worker >= PebbleLayout.pebble * min(zoom, 1))
            #expect(lead <= MapShelf.leadCap && worker <= MapShelf.workerCap)
        }
        // Up close an uncrowded hollow reaches the targets; a crowded one at overview stays a small dot.
        #expect(MapShelf.cellDiameter(base: PebbleLayout.pebble, fill: roomy, zoom: 0.8, lead: false) >= 34)
        #expect(MapShelf.cellDiameter(base: PebbleLayout.dispatcher, fill: roomy, zoom: 0.8, lead: true) >= 46)
        #expect(MapShelf.cellDiameter(base: PebbleLayout.pebble, fill: crowded, zoom: 0.18, lead: false) < 16)
    }
}
