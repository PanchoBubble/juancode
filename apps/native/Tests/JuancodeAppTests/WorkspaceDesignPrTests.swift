import AppKit
import SwiftUI
import Testing
import Observation
import os
import JuancodeCore
import JuancodeWire
@testable import JuancodeApp

@MainActor @Suite(.serialized) struct WorkspaceDesignPrTests {
    #if DEBUG
    @Test func closingDesignReturnsToMap() async throws {
        _ = NSApplication.shared
        let app = AppModel(core: FakeOracleCore([]))
        let oracle = OracleModel(app: app)
        let project = app.agentMapProject.map(mainCheckoutFolder) ?? "/tmp/fixture"
        let decoder = JSONDecoder()
        let docs = try decoder.decode([DesignDoc].self, from: Data(#"""
        [{"path":"/tmp/fixture/test.fig","name":"Test","mtimeMs":1}]
        """#.utf8))
        let frames = try decoder.decode([DesignPage].self, from: Data(#"""
        [{"id":"page","name":"Page","frames":[{"id":"one","name":"One","width":10,"height":10}]}]
        """#.utf8))
        app.designs.setListingForTesting(docs: [project: docs], pages: [:])
        let prefs = try #require(UserDefaults(suiteName: "DesignClose-\(UUID())"))
        prefs.set(false, forKey: DesignCanvasSwitch.key)
        let host = NSHostingView(rootView: AgentMapView().environment(app).environment(oracle)
            .environment(Shortcuts()).defaultAppStorage(prefs))
        let window = NSWindow(contentRect: CGRect(x: -10000, y: -10000, width: 1200, height: 700),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }
        app.agentMapCommand = .designs
        await Nap.ms(350)
        #expect(app.agentMapActivePanel == .designs && app.designs.shown == nil)
        app.designs.setListingForTesting(docs: [project: docs], pages: [docs[0].path: frames])
        await Nap.ms(350)
        let frame = try #require(app.designs.shown)
        app.openAgentMap()
        // The outgoing panel can mount its list again during the close animation.
        await Nap.ms(400)
        #expect(app.designs.shown == nil && app.agentMapActivePanel == nil)

        app.agentMapCommand = .designs
        await Nap.ms(350)
        #expect(app.designs.shown == frame)
        app.agentMap(.architecture)
        await Nap.ms(350)
        #expect(app.agentMapActivePanel == .architecture && app.designs.shown == nil)
        app.agentMap(.architecture)
        await Nap.ms(350)
        #expect(app.agentMapActivePanel == nil)

        app.agentMap(.architecture)
        await Nap.ms(350)
        app.agentMap(.designs)
        await Nap.ms(350)
        #expect(app.agentMapActivePanel == .designs && app.designs.shown == frame)
        app.designs.shown = nil
        await Nap.ms(400)
        #expect(app.designs.shown == nil && app.agentMapActivePanel == nil)
    }
    #endif

    @Test func designOpeningRespectsScopeExplicitPicksAndPendingFrames() throws {
        let decoder = JSONDecoder()
        let docs = try decoder.decode([String: [DesignDoc]].self, from: Data(#"""
        {"a":[{"path":"old","name":"Old","mtimeMs":1},{"path":"new","name":"New","mtimeMs":2}],
         "b":[{"path":"other","name":"Other","mtimeMs":3}]}
        """#.utf8))
        let frames = try decoder.decode([DesignPage].self, from: Data(#"""
        [{"id":"empty","name":"Empty","frames":[]},
         {"id":"page","name":"Page","frames":[{"id":"one","name":"One","width":10,"height":10}]}]
        """#.utf8))
        var pages = ["old": frames, "other": frames]
        func pick(_ project: String?, path: String? = nil, last: ShownDesignFrame? = nil) -> ShownDesignFrame? {
            DesignsStore.openingFrame(project: project, path: path, last: last, docs: docs, pages: pages, errors: [:])
        }
        #expect(pick("empty") == nil)
        #expect(pick("a") == nil)
        pages["new"] = frames
        let old = try #require(pick("a", path: "old"))
        #expect(old.path == "old")
        #expect(pick("a")?.path == "new")
        #expect(pick(nil)?.path == "other")
        #expect(pick(nil, last: old) == old)
        #expect(pick("b", last: old)?.path == "other")
        #expect(pick(nil, path: "new", last: old)?.path == "new")
        pages["new"] = []
        #expect(pick("a")?.path == "old")
    }

    @Test func architectureTopicsStayOutOfDesigns() async {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [DesignListHTTPStub.self]
        let store = DesignsStore(session: URLSession(configuration: config))
        let poll = Task { await store.poll(projects: ["/tmp/p"]) }
        for _ in 0..<100 where !store.loaded { await Nap.ms(20) }
        poll.cancel()
        #expect(store.docs["/tmp/p"]?.map(\.name) == ["a.fig"])
        #expect(store.architectureDocs["/tmp/p"]?.map(\.name) == ["shop"])
        store.openArchitecture("/tmp/p/architecture/shop/model.c4")
        #expect(store.shown == nil)
        #expect(store.architectureShown(project: "/tmp/p")?.docName == "shop")
        #expect(store.architectureShown(project: "/tmp/other") == nil)
    }

    @Test func designLinkPublishesOnlyAfterDurableSaveAndKeepsPriorRecipientOnFailure() async {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [DesignLinkHTTPStub.self]
        let store = DesignsStore(session: URLSession(configuration: config))
        let path = "/tmp/design-link.fig"
        DesignLinkHTTPStub.status.withLock { $0 = 500 }
        await store.link(path, to: "unsaved")
        #expect(store.recipients[path] == nil)
        #expect(store.chatErrors[path]?.hasPrefix("Link not saved:") == true)
        DesignLinkHTTPStub.status.withLock { $0 = 200 }
        await store.link(path, to: "saved")
        #expect(store.recipients[path] == "saved")
        #expect(store.chatErrors[path] == nil)
        DesignLinkHTTPStub.status.withLock { $0 = 500 }
        await store.link(path, to: "unsaved-replacement")
        #expect(store.recipients[path] == "saved")
    }

    @Test func pinAndCommentsShareTheReplyUntilItIsSaved() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [DesignLinkHTTPStub.self]
        let store = DesignsStore(session: URLSession(configuration: config))
        let path = "/tmp/reply.fig"
        store.commentReplies[path] = ["pin": "Keep this"]
        DesignLinkHTTPStub.status.withLock { $0 = 500 }
        await #expect(throws: (any Error).self) {
            try await store.updateComment(path: path, id: "pin", reply: "Keep this")
        }
        #expect(store.commentReplies[path]?["pin"] == "Keep this")
        #expect(store.commentRevision == 0)

        DesignLinkHTTPStub.status.withLock { $0 = 200 }
        try await store.updateComment(path: path, id: "pin", reply: "Earlier text")
        #expect(store.commentReplies[path]?["pin"] == "Keep this")
        try await store.updateComment(path: path, id: "pin", reply: "Keep this")
        #expect(store.commentReplies[path]?["pin"] == nil)
        #expect(store.commentRevision == 2)
    }

    private func row(_ number: Int, project: String = "/tmp/juancode", watcher: String? = nil, needs: Bool = false) -> MapPrRow {
        let pr = PullRequest(number: number, title: "Recover saved output \(number)",
            url: "https://github.com/test/juancode/pull/\(number)", branch: "recovery", draft: false,
            checks: .pending, author: "owner", checkCount: 8, passedCount: 5, unresolvedComments: 2)
        return MapPrRow(row: ViewerPr(pr: pr, repo: "test/juancode", reason: .mine), cwd: project,
            tracked: nil, watcher: watcher, watcherTitle: watcher, chains: [], needsYou: needs)
    }

    @Test func designRoutingFollowsHandoversAndNeverUsesAnUnrelatedSession() {
        _ = NSApplication.shared
        let app = AppModel(core: FakeOracleCore([]))
        let path = "/tmp/design-routing.fig"
        app.designs.recipients[path] = "author"
        app.handoffOutcomes["author"] = .succeeded(successor: "next", warnings: [])
        app.handoffOutcomes["next"] = .succeeded(successor: "latest", warnings: [])
        #expect(app.designSessionId(path) == "latest")
        #expect(app.designChatTarget(path) == nil)
        app.designs.recipients[path] = "explicit-provider"
        #expect(app.designSessionId(path) == "explicit-provider")
        #expect(app.designChatTarget(path) == nil)
        #expect(app.designSessionId("/tmp/missing.fig") == nil)
    }

    @Test func designHandoffSendsTheChoiceAndTheNextMessageGoesToTheNewSession() {
        _ = NSApplication.shared
        func meta(_ id: String, _ provider: ProviderId, successorOf: String? = nil) -> SessionMeta {
            var m = SessionMeta(id: id, provider: provider, cwd: "/tmp/p", title: id, status: .running,
                exitCode: nil, createdAt: successorOf == nil ? 1 : 2, updatedAt: 2, cliSessionId: nil,
                skipPermissions: false, worktreePath: nil, usage: nil)
            m.successorOf = successorOf
            return m
        }
        // No choice, or the same provider with its own model, is the handoff every sidecar knows.
        #expect(SessionHandoff.request(nil, from: .claude) == ("handoff", [:]))
        #expect(SessionHandoff.request(.init(provider: .claude), from: .claude) == ("handoff", [:]))
        #expect(SessionHandoff.request(.init(provider: .claude, model: "haiku"), from: .claude)
                == ("handoff/to", ["model": "haiku"]))
        #expect(SessionHandoff.request(.init(provider: .codex), from: .claude)
                == ("handoff/to", ["provider": "codex"]))

        let old = meta("old", .claude), next = meta("next", .codex, successorOf: "old")
        let app = AppModel(core: FakeOracleCore([old, next], liveIds: ["old", "next"]))
        app.sessions = [old, next]
        app.designs.recipients["/tmp/handed.fig"] = "old"
        #expect(app.designChatTarget("/tmp/handed.fig")?.id == "next")
        // A successor on another provider is still this session carrying on.
        #expect(SessionHandoff.isRollover(from: old, to: next))
    }

    @Test func projectScopeExcludesOtherProjectsFromFyiAndKeyboardOrder() {
        let sections = MapPrSections(rows: [row(1, watcher: "agent", needs: true), row(2),
            row(3, project: "/tmp/mobile", needs: true), row(4, project: "/tmp/juancode-worktrees/slot-01")], scope: .onMap, sort: .needsYou, project: "/tmp/juancode")
        #expect(sections.needs.map(\.pr.number) == [1])
        #expect(sections.fyi.map(\.pr.number) == [2, 4])
        #expect(sections.navigationOrder.map(\.pr.number) == [1, 2, 4])
    }

    @Test func stagedPinsStayLocalAndSelectExistingCommentAcrossFrames() throws {
        let sent = try JSONDecoder().decode(DesignChatEntry.self, from: Data(#"""
        {"kind":"owner","id":"turn-one","at":1,"state":"delivered","pins":[
          {"key":"p1","frameId":"frame-one","nodeIds":[],"text":"Keep the saved log","commentId":"comment-one",
           "state":"question","region":{"x":10,"y":20,"width":0,"height":0}}]}
        """#.utf8))
        let fresh = DesignChatPin(key: "p2", frameId: "frame-two", region: DesignRegion(x: 30, y: 40, width: 0, height: 0), text: "Export this")
        let draft = DesignDraft(text: "Please fix both", pins: [fresh])
        let store = DesignsStore()
        store.drafts["/tmp/one.fig"] = draft
        store.commentReplies["/tmp/one.fig"] = ["comment-one": "Keep the partial line"]
        #expect(DesignChatPins.sent([sent])["comment-one"]?.id == "turn-one|p1")
        #expect(DesignChatPins.onCanvas([sent], draft: draft, frame: "frame-two").map(\.state) == ["draft"])
        #expect(DesignChatPins.sent([sent])["p2"] == nil)
        #expect(store.drafts["/tmp/one.fig"] == draft)
        #expect(store.commentReplies["/tmp/two.fig"] == nil)
        #expect(store.commentReplies["/tmp/one.fig"]?["comment-one"] == "Keep the partial line")
    }

    @Test func mountedPrKeyboardUsesVisibleOrderAndExistingActions() async throws {
        _ = NSApplication.shared
        let app = AppModel(core: FakeOracleCore([]))
        let savedProject = app.agentMapProject
        app.agentMapProject = nil
        defer { app.agentMapProject = savedProject }
        let preferences = try #require(UserDefaults(suiteName: "WorkspaceDesignPrTests-\(UUID())"))
        preferences.set(PrSort.needsYou.rawValue, forKey: PrSort.storageKey)
        let state = WorkspacePrTestState()
        let rows = [row(1, needs: true), row(2)]
        let view = AgentMapPrsPanel(rows: rows, chain: nil,
            scope: Binding(get: { state.scope }, set: { state.scope = $0 }),
            selectedPr: Binding(get: { state.selected }, set: { state.selected = $0 }), fetchedAt: nil,
            review: { state.actions.append("review:\($0.pr.number)") },
            openTerminal: { state.actions.append("terminal:\($0.pr.number)") },
            showOnMap: { state.actions.append("map:\($0.pr.number)") }, track: { _ in nil },
            tabs: AgentMapPanelTabs(active: .prs, prs: rows.count, pick: { _ in }, close: {}))
            .environment(app).defaultAppStorage(preferences).preferredColorScheme(.dark)
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: CGRect(x: -10000, y: -10000, width: 521, height: 720),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }
        await Nap.ms(150)
        func key(_ code: UInt16, _ chars: String) throws {
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: chars,
                charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code))
            window.sendEvent(event)
        }
        try key(125, "\u{f701}")
        await Nap.ms(60)
        #expect(state.selected == rows[0].id)
        try key(15, "r")
        try key(5, "g")
        try key(36, "\r")
        #expect(state.actions == ["review:1", "map:1", "terminal:1"])
        try key(125, "\u{f701}")
        await Nap.ms(60)
        #expect(state.selected == rows[1].id)
        if let path = ProcessInfo.processInfo.environment["JUANCODE_DESIGN_PR_SNAPSHOTS"] {
            host.layoutSubtreeIfNeeded()
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
            try #require(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: path).appendingPathComponent("prs.png"))
        }
    }
}

private final class DesignLinkHTTPStub: URLProtocol, @unchecked Sendable {
    static let status = OSAllocatedUnfairLock(initialState: 200)
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let chat = request.url?.path == "/api/designs/chat"
        #expect(request.httpMethod == (chat ? "GET" : "POST"))
        #expect(chat || request.url?.path == "/api/designs/session" || request.url?.path == "/api/designs/comments/update")
        let response = HTTPURLResponse(url: request.url!, statusCode: Self.status.withLock { $0 },
                                       httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data((chat ? "[]" : "{}").utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@MainActor @Observable private final class WorkspacePrTestState {
    var scope = MapPrScope.all
    var selected: String?
    var actions: [String] = []
}

private final class DesignListHTTPStub: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let listing = request.url?.path == "/api/designs"
        let body = listing ? """
            [{"path":"/tmp/p/designs/a.fig","name":"a.fig","mtimeMs":1},
             {"path":"/tmp/p/architecture/shop/model.c4","name":"shop","mtimeMs":2,"kind":"architecture"}]
            """ : "[]"
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                            cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
