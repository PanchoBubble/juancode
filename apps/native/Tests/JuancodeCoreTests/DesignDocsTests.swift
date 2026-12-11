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
}
