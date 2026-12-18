import Foundation
import Testing
@testable import JuancodeCore

/// The Designs panel reads the sidecar's design routes (apps/oracle-mcp/src/design-tools.ts).
@Suite struct DesignDocsTests {
    @Test func decodesTheSidecarsDocsAndFrames() throws {
        let docs = try JSONDecoder().decode([DesignDoc].self, from: Data(
            #"[{"path":"/p/designs/app/card.fig","name":"app/card.fig","mtimeMs":1765300000123.456}]"#.utf8))
        #expect(docs == [DesignDoc(path: "/p/designs/app/card.fig", name: "app/card.fig", mtimeMs: 1765300000123.456)])
        let pages = try JSONDecoder().decode([DesignPage].self, from: Data(
            #"[{"id":"0:1","name":"Page 1","frames":[{"id":"1:2","name":"Card","width":200,"height":120}]}]"#.utf8))
        #expect(pages[0].frames == [DesignFrame(id: "1:2", name: "Card", width: 200, height: 120)])
    }

    /// juancode-jx9m.9: a worktree's design edit must not relist; a new doc under a listed project must.
    @Test func onlyDocsUnderAListedProjectsDesignsDirAreListable() {
        let projects = ["/w/juancode", "/w/other/"]
        #expect(DesignDoc.isListable("/w/juancode/designs/a/new.fig", projects: projects))
        #expect(DesignDoc.isListable("/w/other/designs/x.fig", projects: projects))
        #expect(!DesignDoc.isListable("/w/juancode-worktrees/slot-3/designs/x.fig", projects: projects))
        #expect(!DesignDoc.isListable("/w/juancode/other/x.fig", projects: projects))
    }

    /// juancode-3jpq: states named the way agents name them are one screen, not one row each.
    @Test func groupsStatesNamedWithAnySeparatorIntoOneScreen() {
        func f(_ id: String, _ name: String) -> DesignFrame { DesignFrame(id: id, name: name, width: 10, height: 10) }
        let screens = DesignScreen.group([
            f("1", "My tasks · default"), f("2", "My tasks · hover"), f("3", "Assistant · default"),
            f("4", "Assistant · hover"), f("5", "Before · Today"), f("6", "After · Today"),
            f("7", "Titlebar - now"), f("8", "Titlebar – proposed"), f("9", "Card / Empty"), f("10", "Card / Full"),
            f("11", "Settings · proposed"), f("12", "Plain"),
        ])
        #expect(screens.map(\.name) == ["My tasks", "Assistant", "Today", "Titlebar", "Card", "Settings · proposed", "Plain"])
        #expect(screens.map { $0.states.map(\.id) } == [["1", "2"], ["3", "4"], ["5", "6"], ["7", "8"], ["9", "10"], ["11"], ["12"]])
        #expect(screens[0].states.map(screens[0].stateName) == ["default", "hover"])
        #expect(screens[2].states.map(screens[2].stateName) == ["Before", "After"])
        #expect(screens[5].stateName(screens[5].states[0]) == "Settings · proposed")
    }

    @Test func pngURLKeepsPathsIntactAndChangesWithTheDocVersion() throws {
        let base = URL(string: "http://127.0.0.1:4281")!
        let path = "/p/designs/a+b c&d.fig"
        let v1 = DesignRoutes.png(base, path: path, frame: "1:2", scale: 0.5, version: 100)
        let q = try #require(URLComponents(url: v1, resolvingAgainstBaseURL: false)?.percentEncodedQuery)
        #expect(q.contains("%2B") && !q.contains("+"))
        let items = URLComponents(url: v1, resolvingAgainstBaseURL: false)?.queryItems ?? []
        #expect(items.first { $0.name == "path" }?.value == path)
        #expect(v1 != DesignRoutes.png(base, path: path, frame: "1:2", scale: 0.5, version: 101))
        #expect(DesignRoutes.scale(fitting: 600, width: 100_000) > 0)
    }

    /// Wire shape of GET /api/designs/comments.
    @Test func decodesComments() throws {
        let comments = try JSONDecoder().decode([DesignComment].self, from: Data(#"""
            [{"id":"c1","text":"Bigger","author":"juan","createdAt":"2026-12-09T21:00:00Z","resolved":false,
              "region":{"x":10,"y":20,"width":50,"height":30},"nodeIds":["1:3","1:4"],
              "replies":[{"id":"r1","author":"agent","text":"On it","createdAt":"2026-12-09T21:01:00Z"}]}]
            """#.utf8))
        #expect(comments[0].region == DesignRegion(x: 10, y: 20, width: 50, height: 30))
        #expect(comments[0].replies.map(\.text) == ["On it"])
    }

    /// juancode-r9e3.1/.4: the event stream and the chat as the sidecar sends them
    /// (apps/oracle-mcp/src/design-events.ts, design-chat.ts); `pins` differs per kind.
    @Test func decodesEditEventsAndEveryChatEntryKind() throws {
        let e = try #require(DesignEvent.parse(sseLine: #"data: {"kind":"edit","path":"/p/designs/a.fig","mtimeMs":5,"frames":["1:2"],"nodes":[{"id":"1:3","frameId":"1:2","x":1,"y":2,"width":3,"height":4}],"sessionId":"s1","tool":"set_text","summary":"set_text on Title","pins":["c1"],"at":9}"#))
        #expect(e.sessionId == "s1" && e.frames == ["1:2"] && e.nodes[0].frameId == "1:2")
        #expect(DesignEvent.parse(sseLine: ": hb") == nil)
        let chat = try JSONDecoder().decode([DesignChatEntry].self, from: Data(#"""
            [{"kind":"owner","id":"o1","turn":1,"at":1,"text":"Keep it","to":"s1","state":"failed","reason":"exited",
              "pins":[{"key":"a","frameId":"1:2","region":{"x":0,"y":0,"width":0,"height":0},"nodeIds":["1:3"],
                       "text":"Bold","commentId":"c1","state":"question"}]},
             {"kind":"edit","id":"e1","turn":1,"at":2,"sessionId":"s1","frames":["1:2"],"nodes":[],"tool":"set_text",
              "summary":"set_text on Title","pins":["c1"],"likely":true,"count":2},
             {"kind":"agent","id":"a1","turn":1,"at":3,"sessionId":"s1","text":"Done",
              "pins":[{"commentId":"c1","status":"question","note":"Which?"}]}]
            """#.utf8))
        #expect(chat[0].pins[0].state == "question" && chat[0].state == "failed" && chat[0].reason == "exited")
        #expect(chat[1].edited == ["c1"] && chat[1].likely && chat[1].count == 2)
        #expect(chat[2].replies[0].note == "Which?")
    }

    @Test func baselineSeedsExistingDocsWithoutSwallowingNewFigs() {
        var state = DesignSeenState()
        let existing = [
            DesignDoc(path: "/p/designs/a.fig", name: "a.fig", mtimeMs: 100),
            DesignDoc(path: "/p/designs/b.fig", name: "b.fig", mtimeMs: 200),
        ]
        let seeded = state.reconcile(project: "/p", docs: existing)
        #expect(seeded)
        #expect(state.baselinedProjects.contains("/p"))
        #expect(state.unseenCount(in: ["/p": existing]) == 0)

        // Brand-new .fig created after startup must count as unseen/new until opened.
        let created = DesignDoc(path: "/p/designs/new.fig", name: "new.fig", mtimeMs: 300)
        let afterCreate = existing + [created]
        let afterCreateChanged = state.reconcile(project: "/p", docs: afterCreate)
        #expect(!afterCreateChanged)
        #expect(state.isUnseen(created))
        #expect(state.isNew(created))
        #expect(!state.isUnseen(existing[0]))
        #expect(state.unseenCount(in: ["/p": afterCreate]) == 1)

        // A project initially empty is still baselined, so its first .fig created later counts as unseen.
        let emptySeeded = state.reconcile(project: "/empty", docs: [])
        #expect(emptySeeded)
        let first = DesignDoc(path: "/empty/designs/first.fig", name: "first.fig", mtimeMs: 400)
        let firstChanged = state.reconcile(project: "/empty", docs: [first])
        #expect(!firstChanged)
        #expect(state.isUnseen(first) && state.isNew(first))
        #expect(state.unseenCount(in: ["/p": afterCreate, "/empty": [first]]) == 2)
    }

    @Test func detectsMtimeUpdatesAndRespectsShownDocAndUpgradeBaseline() {
        var state = DesignSeenState()
        let v1 = DesignDoc(path: "/p/designs/a.fig", name: "a.fig", mtimeMs: 100)
        state.reconcile(project: "/p", docs: [v1])
        #expect(state.unseenCount(in: ["/p": [v1]]) == 0)

        // mtimeMs advances while not shown -> unseen (updated, not new).
        let v2 = DesignDoc(path: "/p/designs/a.fig", name: "a.fig", mtimeMs: 150)
        state.reconcile(project: "/p", docs: [v2])
        #expect(state.isUnseen(v2))
        #expect(!state.isNew(v2))
        #expect(state.unseenCount(in: ["/p": [v2]]) == 1)

        // mtimeMs advances while shown -> marked seen immediately.
        let v3 = DesignDoc(path: "/p/designs/a.fig", name: "a.fig", mtimeMs: 200)
        let shownChanged = state.reconcile(project: "/p", docs: [v3], shownPath: v3.path)
        #expect(shownChanged)
        #expect(!state.isUnseen(v3))
        #expect(state.unseenCount(in: ["/p": [v3]]) == 0)

        // Upgrade from prior UserDefaults (seen populated, baselinedProjects empty):
        // preserves existing unseen updates while seeding untouched legacy docs.
        var upgraded = DesignSeenState(seen: ["/p/designs/a.fig": 100], baselinedProjects: [])
        let legacy = DesignDoc(path: "/p/designs/old.fig", name: "old.fig", mtimeMs: 80)
        upgraded.reconcile(project: "/p", docs: [v2, legacy])
        #expect(upgraded.isUnseen(v2))
        #expect(!upgraded.isUnseen(legacy))
        #expect(upgraded.unseenCount(in: ["/p": [v2, legacy]]) == 1)
    }

    @Test func markSeenDecrementsUnseenCountAndPersistsAcrossRelaunch() {
        var state = DesignSeenState()
        let a = DesignDoc(path: "/p/designs/a.fig", name: "a.fig", mtimeMs: 100)
        state.reconcile(project: "/p", docs: [a])

        let aUpdated = DesignDoc(path: "/p/designs/a.fig", name: "a.fig", mtimeMs: 200)
        let bNew = DesignDoc(path: "/p/designs/b.fig", name: "b.fig", mtimeMs: 300)
        let docs = ["/p": [aUpdated, bNew]]
        state.reconcile(project: "/p", docs: docs["/p"]!)
        #expect(state.unseenCount(in: docs) == 2)

        let markedB = state.markSeen(path: bNew.path, mtimeMs: bNew.mtimeMs)
        #expect(markedB)
        #expect(!state.isUnseen(bNew))
        #expect(state.unseenCount(in: docs) == 1)
        // Marking the same version again is a no-op.
        let markedBAgain = state.markSeen(path: bNew.path, mtimeMs: bNew.mtimeMs)
        #expect(!markedBAgain)

        // Simulate relaunch from persisted seen + baselinedProjects.
        var relaunched = DesignSeenState(seen: state.seen, baselinedProjects: state.baselinedProjects)
        relaunched.reconcile(project: "/p", docs: docs["/p"]!)
        #expect(relaunched.unseenCount(in: docs) == 1)
        #expect(relaunched.isUnseen(aUpdated) && !relaunched.isUnseen(bNew))

        let markedA = relaunched.markSeen(path: aUpdated.path, mtimeMs: aUpdated.mtimeMs)
        #expect(markedA)
        #expect(relaunched.unseenCount(in: docs) == 0)
    }

    @Test func checkoutMtimeBumpOnUnchangedBytesStaysSeen() {
        var state = DesignSeenState()
        let v1 = DesignDoc(path: "/p/designs/a.fig", name: "a.fig", mtimeMs: 100, contentHash: "h1")
        state.reconcile(project: "/p", docs: [v1])
        // A rebase rewrites the same bytes: newer mtime, same hash.
        let rebased = DesignDoc(path: "/p/designs/a.fig", name: "a.fig", mtimeMs: 500, contentHash: "h1")
        #expect(!state.isUnseen(rebased))
        state.reconcile(project: "/p", docs: [rebased])
        #expect(state.seen[rebased.path] == 500)
        // New bytes are unseen again.
        let edited = DesignDoc(path: "/p/designs/a.fig", name: "a.fig", mtimeMs: 600, contentHash: "h2")
        #expect(state.isUnseen(edited))
        // An older sidecar without hashes falls back to mtime.
        #expect(state.isUnseen(DesignDoc(path: "/p/designs/a.fig", name: "a.fig", mtimeMs: 700)))

        // A doc seen before hashes existed learns its hash on the next listing, then survives a bump.
        var legacy = DesignSeenState(seen: ["/p/designs/b.fig": 100], baselinedProjects: ["/p"])
        legacy.reconcile(project: "/p", docs: [DesignDoc(path: "/p/designs/b.fig", name: "b.fig", mtimeMs: 100, contentHash: "hb")])
        #expect(!legacy.isUnseen(DesignDoc(path: "/p/designs/b.fig", name: "b.fig", mtimeMs: 900, contentHash: "hb")))
    }

    @Test func markAllSeenClearsEveryUnseenDoc() {
        var state = DesignSeenState(baselinedProjects: ["/p", "/q"])
        let docs = [
            "/p": [DesignDoc(path: "/p/designs/a.fig", name: "a.fig", mtimeMs: 1, contentHash: "x")],
            "/q": [DesignDoc(path: "/q/designs/b.fig", name: "b.fig", mtimeMs: 2)],
        ]
        #expect(state.unseenCount(in: docs) == 2)
        let marked = state.markAllSeen(in: docs)
        #expect(marked && state.unseenCount(in: docs) == 0)
        let markedAgain = state.markAllSeen(in: docs)
        #expect(!markedAgain)
    }

    @Test func worktreesFoldIntoTheirMainCheckout() {
        #expect(mainCheckoutFolder("/w/juancode-worktrees/slot-22") == "/w/juancode")
        #expect(mainCheckoutFolder("/w/juancode-worktrees/slot-22/apps/native") == "/w/juancode")
        #expect(mainCheckoutFolder("/w/luma-core/.claude/worktrees/projects-header") == "/w/luma-core")
        #expect(mainCheckoutFolder("/w/juancode") == "/w/juancode")
        #expect(mainCheckoutFolder("/w/juancode-worktrees") == "/w/juancode-worktrees")
    }

}
