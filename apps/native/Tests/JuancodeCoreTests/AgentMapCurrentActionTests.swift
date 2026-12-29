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

    @Test func aRecordDecodesFromTheMessagesRowKeepingOnlyItsTarget() throws {
        let row = #"{"seq":3,"atMs":5,"turn":"t","role":"toolCall","tool":"Bash","text":"{\"command\":\"rm -rf build\\nls\"}"}"#
        #expect(try JSONDecoder().decode(R.self, from: Data(row.utf8)) == R(role: "toolCall", tool: "Bash", atMs: 5, target: "rm -rf build", seq: 3))
        // Prose rows never keep any of their text.
        let prose = #"{"role":"assistant","text":"{\"file_path\":\"/a/b.swift\"}"}"#
        #expect(try JSONDecoder().decode(R.self, from: Data(prose.utf8)).target == nil)
    }

    // juancode-tsoj.4: the live cue's target is short and never the full input.
    @Test func theTargetIsAFileNameOrACommandPrefixBounded() {
        #expect(MapCurrentAction.target(input: #"{"file_path":"/x/apps/SidebarChainRow.swift","old_string":"a"}"#)
                == "SidebarChainRow.swift")
        #expect(MapCurrentAction.target(input: #"{"command":["bash","-lc","bd   ready"]}"#) == "bd ready")
        #expect(MapCurrentAction.target(input: #"{"url":"https://example.com/a?b"}"#) == "example.com")
        #expect(MapCurrentAction.target(input: "not json") == nil)
        #expect(MapCurrentAction.target(input: #"{"content":"secret"}"#) == nil)
        let long = MapCurrentAction.target(input: #"{"command":"\#(String(repeating: "x", count: 200))"}"#)
        #expect(long?.count == MapCurrentAction.targetLimit)
        #expect(long?.hasSuffix("…") == true)
    }

    @Test func theCueNamesToolTargetAndElapsedOrAFallback() {
        let now = Date(timeIntervalSince1970: 10_000)
        let ms = { (secondsAgo: Int) in 10_000_000 - secondsAgo * 1000 }
        #expect(MapCurrentAction(tool: "Edit", running: true, atMs: ms(120), target: "SidebarChainRow.swift").cue(now: now)
                == "Edit SidebarChainRow.swift · 2m")
        #expect(MapCurrentAction(tool: "Bash", running: true, atMs: ms(12), target: "bd ready").cue(now: now) == "Bash bd ready · 12s")
        #expect(MapCurrentAction(tool: "Bash", running: false, atMs: ms(5), target: "x").cue(now: now) == "thinking · 5s")
        func s(_ state: MapState, exit: Int? = nil) -> MapSession {
            MapSession(id: "a", seatKey: "a", title: "t", status: MapStatus(state: state, processGone: false),
                       predecessors: [], children: [], subchains: [], exitCode: exit)
        }
        #expect(MapLiveCue.text(s(.idle), action: nil, updatedAtMs: ms(360), now: now) == "idle 6m")
        #expect(MapLiveCue.text(s(.failed, exit: 1), action: nil, updatedAtMs: nil, now: now) == "exit 1")
        #expect(MapLiveCue.text(s(.starting), action: nil, updatedAtMs: nil, now: now) == "queued")
        #expect(MapLiveCue.text(s(.working), action: nil, updatedAtMs: nil, now: now) == "working")
        #expect(MapLiveCue.text(s(.needsYou), action: nil, updatedAtMs: nil, now: now) == nil)
        #expect(MapLiveCue.elapsed(sinceMs: ms(7200), now: now) == "2h")
    }

    @Test func liveOnlyKeepsGroupsWithLiveNeedsYouOrFailedWork() {
        let states: [String: MapState] = ["i": .idle, "d": .done, "n": .needsYou, "f": .failed, "w": .working]
        #expect(!MapLiveCue.keeps(["i", "d"], states: states))
        #expect(MapLiveCue.keeps(["i", "n"], states: states))
        #expect(MapLiveCue.keeps(["f"], states: states))
        #expect(MapLiveCue.keeps(["d", "w"], states: states))
    }

    /// Wire compatibility (juancode-m3mt.21): the daemon's `toolRecords` frame, the literal
    /// `tool_records_is_flat_and_carries_the_rows_as_given` in wire.rs encodes.
    @Test func theToolRecordsFrameDecodesToTheRowsARunningCueReads() throws {
        let json = #"{"type":"toolRecords","sessionId":"s-1","records":[{"seq":6,"role":"user"},"#
            + #"{"seq":7,"role":"toolCall","tool":"Edit","atMs":1000,"text":"{\"file_path\":\"/a/b.swift\"}"}]}"#
        let body = try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        let frame = try #require(MapCurrentAction.records(frame: body))
        #expect(frame.sessionId == "s-1")
        #expect(frame.records == [R(role: "user", seq: 6), R(role: "toolCall", tool: "Edit", atMs: 1000, target: "b.swift", seq: 7)])
        #expect(MapCurrentAction.from(frame.records, live: true)?.cue(now: Date(timeIntervalSince1970: 3)) == "Edit b.swift · 2s")
        #expect(MapCurrentAction.records(frame: ["sessionId": "s-1"]) == nil)
    }
}
