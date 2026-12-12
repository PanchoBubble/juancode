import Foundation
import Testing
@testable import JuancodeCore

/// The hover chip's latest tool (juancode-l4im.23): "Running" only for a call still open
/// in a live turn, never for a replayed or finished one.
@Suite struct AgentMapCurrentActionTests {
    private typealias R = MapCurrentAction.Record

    @Test func anOpenCallInALiveTurnIsRunning() {
        let rows = [R(role: "user"), R(role: "toolCall", tool: "Bash", atMs: 1), R(role: "toolResult"),
                    R(role: "toolCall", tool: "Edit", atMs: 2)]
        #expect(MapCurrentAction.from(rows, live: true) == MapCurrentAction(tool: "Edit", running: true, atMs: 2))
        // The same rows from a session that is not working are only the last tool.
        #expect(MapCurrentAction.from(rows, live: false)?.running == false)
    }

    @Test func anAnsweredOrFollowedCallIsTheLastTool() {
        let answered = [R(role: "toolCall", tool: "Edit"), R(role: "toolResult")]
        #expect(MapCurrentAction.from(answered, live: true)?.running == false)
        let replied = [R(role: "toolCall", tool: "Edit"), R(role: "assistant")]
        #expect(MapCurrentAction.from(replied, live: true)?.running == false)
        // Two parallel calls with one result back: one is still open.
        let parallel = [R(role: "assistant"), R(role: "toolCall", tool: "Read"), R(role: "toolCall", tool: "Grep"),
                        R(role: "toolResult")]
        #expect(MapCurrentAction.from(parallel, live: true) == MapCurrentAction(tool: "Grep", running: true, atMs: nil))
        #expect(MapCurrentAction.from([R(role: "user"), R(role: "assistant")], live: true) == nil)
    }

    @Test func theLabelNamesTheToolAndItsAge() {
        let now = Date(timeIntervalSince1970: 10_000)
        #expect(MapCurrentAction(tool: "Edit", running: true, atMs: 1).label(now: now) == "Running Edit")
        #expect(MapCurrentAction(tool: "Edit", running: false, atMs: 10_000_000 - 240_000).label(now: now)
                == "Last tool · Edit · 4m")
        #expect(MapCurrentAction(tool: "Edit", running: false, atMs: nil).label(now: now) == "Last tool · Edit")
    }

    @Test func aRecordDecodesFromTheMessagesRowWithoutItsText() throws {
        let row = #"{"seq":3,"atMs":5,"turn":"t","role":"toolCall","tool":"Bash","text":"{\"command\":\"rm\"}"}"#
        #expect(try JSONDecoder().decode(R.self, from: Data(row.utf8)) == R(role: "toolCall", tool: "Bash", atMs: 5))
    }
}
