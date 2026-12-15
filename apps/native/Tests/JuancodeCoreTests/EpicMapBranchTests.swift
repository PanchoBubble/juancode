import Testing
import JuancodeWire
@testable import JuancodeCore

@Suite struct EpicMapBranchTests {
    typealias Node = EpicMapGeometry.Node
    private let roots = [Node(id: "epic", sessionID: "lead", children: [
        Node(id: "worker", sessionID: "first", children: [
            Node(id: "nested", children: [Node(id: "leaf", sessionID: "leaf-live")])
        ]), Node(id: "sibling")
    ])]

    @Test func arbitraryDepthBacktracksOneLevelAndBreadcrumbReturnsToAncestor() {
        var branch = EpicMapBranch()
        branch.open("leaf", in: roots)
        #expect(branch.path == ["epic", "worker", "nested", "leaf"])
        #expect(branch.nodes(in: roots).last?.sessionID == "leaf-live")
        let didBack = branch.back()
        #expect(didBack)
        #expect(branch.path.last == "nested")
        branch.returnTo("epic")
        #expect(branch.path == ["epic"])
        let didReturn = branch.back()
        #expect(didReturn)
        let atRoot = branch.back()
        #expect(!atRoot)
    }

    @Test func successorUsesSameBranchAndRemovedAncestryReturnsToNearestSurvivor() {
        var branch = EpicMapBranch()
        branch.open("worker", in: roots)
        var updated = roots
        updated[0].children[0].sessionID = "successor"
        branch.reconcile(in: updated)
        #expect(branch.nodes(in: updated).last?.sessionID == "successor")
        #expect(branch.path == ["epic", "worker"])
        updated[0].children.removeFirst()
        branch.reconcile(in: updated)
        #expect(branch.path == ["epic"])
        branch.open("missing", in: updated)
        #expect(branch.path == ["epic"])
        branch.reconcile(in: [])
        #expect(branch.path.isEmpty)
    }

    @Test func overflowSiblingsAreReachableWithoutRepeatingLeadChildren() {
        let workers = (0..<25).map { Node(id: "worker-\($0)", sessionID: "live-\($0)") }
        let epic = EpicMapGeometry.Epic(id: "epic", project: "/p",
            lead: Node(id: "lead", sessionID: "lead-live", children: workers), agents: workers)
        let roots = EpicMapBranch.roots([epic])
        #expect(roots[0].children.count == 25)
        var branch = EpicMapBranch()
        branch.open("worker-24", in: roots)
        #expect(branch.path == ["epic", "worker-24"])
        #expect(branch.nodes(in: roots).last?.sessionID == "live-24")
    }
}

@Suite struct EpicMapTasksTests {
    private func issue(_ id: String, parent: String? = nil, status: String = "open") -> BeadsIssue {
        BeadsIssue(id: id, title: id, status: status, priority: 1, issueType: parent == nil ? "epic" : "task",
                   parent: parent, dependencyCount: 0, dependentCount: 0, ready: true, blocked: false)
    }

    @Test func trackerParentageAndUnassignedTasksStayDistinctFromDispatchParentage() throws {
        let lead = SessionMeta(id: "lead", provider: .codex, cwd: "/p", title: "lead", status: .running, exitCode: nil,
            createdAt: 1, updatedAt: 1, cliSessionId: nil, skipPermissions: false, worktreePath: nil, usage: nil)
        var worker = lead; worker.id = "worker"; worker.title = "worker"
        var mapSession = MapSession(id: "lead", seatKey: "lead", title: "lead", role: "orchestrator",
            status: MapStatus(state: .working, processGone: false), predecessors: [], children: [
                MapSession(id: "worker", seatKey: "worker", title: "worker", role: nil,
                    status: MapStatus(state: .working, processGone: false), predecessors: [], children: [], subchains: [])
            ], subchains: [])
        var second = worker; second.id = "second"; second.updatedAt = 0
        mapSession.children.append(MapSession(id: "second", seatKey: "second", title: "second", role: nil,
            status: MapStatus(state: .working, processGone: false), predecessors: [], children: [], subchains: []))
        let map = AgentMap(chains: [MapChain(slug: "c", name: "c", project: "/p", roots: [mapSession], subchains: [])],
                           unchained: [], links: [])
        let chain = Chain(slug: "c", name: "c", members: [
            ChainMember(kind: .session, ref: "lead", role: "orchestrator"),
            ChainMember(kind: .session, ref: "worker", ticket: "task"),
            ChainMember(kind: .session, ref: "second", ticket: "task")
        ], epic: "epic")
        let snapshot = EpicMapTasks(epics: EpicMapGeometry.epics(from: map),
            issues: ["/p": [issue("epic"), issue("task", parent: "epic"), issue("nested", parent: "task"),
                              issue("leaf", parent: "nested", status: "closed")]],
            book: ChainBook([chain]), sessions: [lead, worker, second], results: [], map: map)
        let root = try #require(snapshot.epics.first)
        #expect(root.agents.count == 2)
        #expect(root.agents.last?.sessionID == "second")
        let task = try #require(root.agents.first)
        #expect(task.sessionID == "worker")
        #expect(task.children.count == 1 && task.children[0].sessionID == nil)
        #expect(task.children[0].children.count == 1)
        #expect(snapshot.tickets[task.children[0].children[0].id]?.issue.isClosed == true)
        var branch = EpicMapBranch()
        branch.open(task.children[0].children[0].id, in: EpicMapBranch.roots(snapshot.epics))
        #expect(branch.path.count == 4)
        let wrongProject = EpicMapTasks(epics: EpicMapGeometry.epics(from: map), issues: ["/other": [issue("epic")]],
            book: ChainBook([chain]), sessions: [lead, worker, second], results: [], map: map)
        #expect(wrongProject.tickets.isEmpty)
        #expect(wrongProject.epics == EpicMapGeometry.epics(from: map))
    }
}
