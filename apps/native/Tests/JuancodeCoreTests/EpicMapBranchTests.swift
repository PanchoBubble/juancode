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

    @Test func structuralInputIgnoresLiveStatusUsageAndUnrelatedAttentionNoise() throws {
        let lead = SessionMeta(id: "lead", provider: .claude, cwd: "/p", title: "lead", status: .running, exitCode: nil,
            createdAt: 1, updatedAt: 10, cliSessionId: nil, skipPermissions: false, worktreePath: nil, usage: nil)
        let solo = SessionMeta(id: "solo", provider: .claude, cwd: "/p", title: "solo", status: .running, exitCode: nil,
            createdAt: 1, updatedAt: 10, cliSessionId: nil, skipPermissions: false, worktreePath: nil, usage: nil)
        func makeMap(state: MapState) -> AgentMap {
            AgentMap(
                chains: [MapChain(slug: "c", name: "c", project: "/p", roots: [
                    MapSession(id: "lead", seatKey: "lead", title: "lead", role: "orchestrator",
                        status: MapStatus(state: state, processGone: false), predecessors: [], children: [], subchains: [])
                ], subchains: [])],
                unchained: [
                    MapSession(id: "solo", seatKey: "solo", title: "solo", role: nil,
                        status: MapStatus(state: state, processGone: false), predecessors: [], children: [], subchains: [])
                ],
                links: []
            )
        }
        let book = ChainBook([Chain(slug: "c", name: "c", members: [
            ChainMember(kind: .session, ref: "lead", role: "orchestrator")
        ], epic: "epic")])
        let issues = ["/p": [issue("epic"), issue("task-1", parent: "epic")]]

        let idleMap = makeMap(state: .idle)
        let workingMap = makeMap(state: .working)
        let base = EpicMapTasks.Input(
            epics: EpicMapGeometry.epics(from: idleMap), issues: issues, book: book,
            sessions: [lead, solo], results: [], map: idleMap
        )

        var leadWithUsage = lead
        leadWithUsage.usage = SessionUsage(inputTokens: 12_000, outputTokens: 3_000, cacheReadTokens: 0,
            cacheWriteTokens: 0, totalTokens: 15_000, costUsd: 0.25,
            contextTokens: 15_000, contextWindow: 200_000, model: "claude")
        var soloWithTick = solo
        soloWithTick.updatedAt = 999
        let nonResultNotice = AttentionItem(id: "n1", sessionId: "lead", kind: "waiting", createdAt: 1,
            updatedAt: 2, acknowledged: false, resolved: false, source: nil, result: nil)

        let afterLiveChurn = EpicMapTasks.Input(
            epics: EpicMapGeometry.epics(from: workingMap), issues: issues, book: book,
            sessions: [leadWithUsage, soloWithTick], results: [nonResultNotice], map: workingMap
        )
        #expect(afterLiveChurn == base)

        // Multiple epics in the same project share pre-grouped project issues and retain saved results.
        let retainedMeta = SessionMeta(id: "retired-worker", provider: .codex, cwd: "/p", title: "done",
            status: .exited, exitCode: 0, createdAt: 1, updatedAt: 5, cliSessionId: nil,
            skipPermissions: false, worktreePath: nil, usage: nil)
        let savedItem = AttentionItem(id: "res-1", sessionId: "retired-worker", kind: "completion",
            createdAt: 5, updatedAt: 5, acknowledged: false, resolved: false, source: nil,
            result: SavedSessionResult(session: retainedMeta, chainId: "c", chainName: "c", role: nil,
                ticket: "task-1", epic: "epic", chainParent: nil, chainMembers: nil,
                messages: [], output: "ok", closedAt: 5))
        let withSaved = EpicMapTasks.Input(
            epics: EpicMapGeometry.epics(from: workingMap), issues: issues, book: book,
            sessions: [leadWithUsage, soloWithTick], results: [nonResultNotice, savedItem], map: workingMap
        )
        #expect(withSaved != base)
        let built = EpicMapTasks(withSaved)
        let taskNode = try #require(built.epics.first?.agents.first)
        #expect(taskNode.sessionID == "retired-worker")
    }
}
