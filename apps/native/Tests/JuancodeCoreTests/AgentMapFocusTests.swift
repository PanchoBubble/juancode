import Foundation
import Testing
@testable import JuancodeCore

/// The map's focus lens: which sessions a chain, origin or project click lights, how the
/// crumbs widen it, and that Needs you outside it is never lost.
@Suite struct AgentMapFocusTests {
    private func s(_ id: String, _ state: MapState = .working, children: [MapSession] = [], subchains: [MapChain] = [],
                   origin: MapAssistantOrigin? = nil) -> MapSession {
        MapSession(id: id, seatKey: id, title: id, role: nil, status: MapStatus(state: state, processGone: false),
                   predecessors: [], children: children, subchains: subchains, origin: origin)
    }

    private let chat = MapAssistantOrigin(id: "chat", title: "Astra 6.3")

    /// juancode: epic (lead, with nested "fixes": f1, f2 asking) from the chat; other: o1 asking.
    /// relay-kit: solo r1.
    private var fixture: (map: AgentMap, groups: [MapProjects.Group]) {
        let fixes = MapChain(slug: "fixes", name: "Map & sidebar fixes", roots: [s("f1"), s("f2", .needsYou)], subchains: [])
        let epic = MapChain(slug: "epic", name: "Epic Coordinator", roots: [s("lead", subchains: [fixes])], subchains: [],
                            origin: chat)
        let other = MapChain(slug: "other", name: "Other", roots: [s("o1", .needsYou)], subchains: [])
        let map = AgentMap(chains: [epic, other], unchained: [s("r1")], links: [],
                           chainHosts: ["fixes": MapChainHost(chain: "epic", session: "lead")])
        let groups = [
            MapProjects.Group(project: "/w/juancode", sessions: ["lead", "f1", "f2"], origin: chat, isChain: true, chainSlug: "epic"),
            MapProjects.Group(project: "/w/juancode", sessions: ["o1"], isChain: true, chainSlug: "other"),
            MapProjects.Group(project: "/w/relay-kit", sessions: ["r1"]),
        ]
        return (map, groups)
    }

    @Test func aChainLightsItsMembersNestedChainsAndCrumbsUpToItsProject() {
        let (map, groups) = fixture
        let r = MapFocusScope.chains(["fixes"]).resolve(in: map, groups: groups)
        #expect(r.sessions == ["f1", "f2"])
        #expect(r.chains == ["fixes"])
        #expect(r.origins == ["chat"])
        #expect(r.crumbs.map(\.title) == ["juancode", "Astra 6.3", "Epic Coordinator", "Map & sidebar fixes"])
        // Each ancestor crumb widens to its level.
        #expect(r.crumbs.map(\.scope) == [.project("/w/juancode"), .origin("chat"), .chains(["epic"]), .chains(["fixes"])])
        let wider = MapFocusScope.chains(["epic"]).resolve(in: map, groups: groups)
        #expect(wider.sessions == ["lead", "f1", "f2"] && wider.chains == ["epic", "fixes"])
    }

    @Test func originAndProjectScopesLightEverythingTheyOwn() {
        let (map, groups) = fixture
        let origin = MapFocusScope.origin("chat").resolve(in: map, groups: groups)
        #expect(origin.sessions == ["lead", "f1", "f2"])
        #expect(origin.crumbs.map(\.title) == ["juancode", "Astra 6.3"])
        let project = MapFocusScope.project("/w/juancode").resolve(in: map, groups: groups)
        #expect(project.sessions == ["lead", "f1", "f2", "o1"])
        #expect(project.chains == ["epic", "fixes", "other"])
        #expect(project.crumbs.map(\.scope) == [.project("/w/juancode")])
        #expect(project.dimmed == 1 && project.needsYouOutside.isEmpty)
    }

    @Test func needsYouOutsideTheLensIsListedAndCounted() {
        let (map, groups) = fixture
        let r = MapFocusScope.chains(["fixes"]).resolve(in: map, groups: groups)
        #expect(r.needsYouOutside == ["o1"])
        #expect(r.dimmed == 3)
        #expect(r.tally == [.working: 1, .needsYou: 1])
    }

    @Test func clickingTheActiveScopeClearsAndShiftCombinesChains() {
        #expect(MapFocusScope.next(nil, click: .chains(["a"])) == .chains(["a"]))
        #expect(MapFocusScope.next(.chains(["a"]), click: .chains(["a"])) == nil)
        #expect(MapFocusScope.next(.project("p"), click: .project("p")) == nil)
        #expect(MapFocusScope.next(.chains(["a"]), click: .chains(["b"])) == .chains(["b"]))
        #expect(MapFocusScope.next(.chains(["a"]), click: .chains(["b"]), shift: true) == .chains(["a", "b"]))
        #expect(MapFocusScope.next(.chains(["a", "b"]), click: .chains(["b"]), shift: true) == .chains(["a"]))
        #expect(MapFocusScope.next(.chains(["a"]), click: .chains(["a"]), shift: true) == nil)
        #expect(MapFocusScope.next(.origin("o"), click: .chains(["a"]), shift: true) == .chains(["a"]))
        let (map, groups) = fixture
        let both = MapFocusScope.chains(["fixes", "other"]).resolve(in: map, groups: groups)
        #expect(both.sessions == ["f1", "f2", "o1"] && both.needsYouOutside.isEmpty)
        #expect(both.crumbs.last?.title == "Map & sidebar fixes + Other")
    }
}
