import Foundation
import Testing
@testable import JuancodeCore

/// The map's project filter (juancode-l4im.27): a chain hides or shows whole, by its lead's
/// project, and filtering never moves a seat.
@Suite struct AgentMapProjectsTests {
    private func meta(_ id: String, parent: String? = nil) -> SessionMeta {
        SessionMeta(id: id, provider: .claude, cwd: "/tmp", title: id, status: .running, exitCode: nil,
                    createdAt: 1, updatedAt: 1, cliSessionId: nil, skipPermissions: false,
                    worktreePath: nil, usage: nil, dormant: false, parentSessionId: parent)
    }

    @Test func aChainFollowsItsLeadsProjectAndCountsEveryPebble() {
        let rows = [meta("lead"), meta("kid", parent: "lead"), meta("solo"), meta("stray")]
        let chain = Chain(slug: "c", members: ["lead", "kid"].map {
            ChainMember(kind: .session, ref: $0, role: $0 == "lead" ? "orchestrator" : nil)
        })
        let map = AgentMap.build(sessions: rows, activities: [:], chains: ChainBook([chain]),
                                 handoffs: [], trackedPrs: [], questionAskers: [])
        // The kid runs in another repo; the chain still belongs to its lead's.
        let project = ["lead": "/w/relay-kit", "kid": "/w/juancode", "solo": "/w/juancode"]
        let groups = MapProjects.groups(map) { project[$0] }
        #expect(groups.map(\.project) == ["/w/relay-kit", "/w/juancode", nil])
        #expect(MapProjects.counts(groups).map(\.project) == ["/w/juancode", "/w/relay-kit"])
        #expect(MapProjects.counts(groups).map(\.count) == [1, 2])
        #expect(MapProjects.hidden(groups, showing: nil).isEmpty)
        #expect(MapProjects.hidden(groups, showing: "/w/juancode") == ["lead", "kid", "stray"])
        // The header and tally read the filtered map (juancode-l4im.52).
        #expect(MapProjects.showing(map, groups: groups, project: "/w/juancode").sessions.map(\.id) == ["solo"])
        #expect(MapProjects.showing(map, groups: groups, project: "/w/relay-kit").sessions.map(\.id) == ["lead", "kid"])
        #expect(MapProjects.showing(map, groups: groups, project: nil) == map)
        // Attribution (juancode-l4im.60): every pebble carries its group's project, the kid too.
        #expect(MapProjects.attribution(groups) == ["lead": "/w/relay-kit", "kid": "/w/relay-kit", "solo": "/w/juancode"])
        #expect(MapProjects.attribution(groups.filter { $0.project != "/w/relay-kit" }).isEmpty)
        // One project, one hue, whatever the checkout path; launches agree because the hash is fixed.
        #expect(MapProjects.hue("/w/juancode") == MapProjects.hue("/other/juancode"))
        #expect(MapProjects.hue("/w/juancode") != MapProjects.hue("/w/relay-kit"))
        #expect((0..<1).contains(MapProjects.hue("/w/relay-kit")))
    }

    @Test func filteringKeepsEverySeatWhereItWas() {
        let tree = [PebbleNode(id: "relay", children: (1...6).map { PebbleNode(id: "r\($0)") }),
                    PebbleNode(id: "search", children: [PebbleNode(id: "ix", children: (1...5).map { PebbleNode(id: "x\($0)") })]),
                    PebbleNode(id: "solo")]
        let full = PebbleLayout.layout(tree, seats: PebbleSeats())
        let shown = full.keeping(tree) { $0 == 1 }
        #expect(Set(shown.pebbles.map(\.id)) == Set(["search", "ix"] + (1...5).map { "x\($0)" }))
        let at = Dictionary(uniqueKeysWithValues: full.pebbles.map { ($0.id, $0.center) })
        #expect(shown.pebbles.allSatisfy { at[$0.id] == $0.center })
        #expect(shown.hollows.allSatisfy { ["search", "ix", PebbleLayout.origin].contains($0.id) })
        #expect(!shown.grounds.isEmpty && shown.grounds.allSatisfy { ["search", "ix"].contains($0.id) })
        #expect(shown.seats == full.seats)
        // All projects is the layout as it was.
        #expect(full.keeping(tree) { _ in true }.pebbles == full.pebbles)
    }
}
