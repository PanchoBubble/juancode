import Testing
@testable import JuancodeApp

/// The map session panel's Peek box and keys (juancode-l4im.20).
@MainActor @Suite struct AgentMapPanelExtrasTests {
    /// A double Return while the first write is in flight queues once, to the session
    /// the message was typed for, and clears the box only after the core confirmed it.
    @Test func peekMessageQueuesOnceToItsSession() async {
        let draft = AgentMapPeekDraft()
        draft.text = "  check the fsync order  "
        var calls: [(String, String)] = []
        var release: CheckedContinuation<Void, Never>?
        let queue: (String, String) async -> Bool = { id, text in
            calls.append((id, text))
            await withCheckedContinuation { release = $0 }
            return true
        }
        let first = Task { await draft.send(to: "s-19", via: queue) }
        while release == nil { await Task.yield() }
        await draft.send(to: "s-20", via: queue)  // the second Return, mid-write
        #expect(draft.text == "  check the fsync order  ")
        release?.resume()
        await first.value
        #expect(calls.count == 1)
        #expect(calls.first?.0 == "s-19")
        #expect(calls.first?.1 == "check the fsync order")
        #expect(draft.text.isEmpty)
    }

    /// A refused write keeps the draft, so nothing typed is lost.
    @Test func refusedQueueKeepsTheDraft() async {
        let draft = AgentMapPeekDraft()
        draft.text = "retry at 3"
        await draft.send(to: "s-1") { _, _ in false }
        #expect(draft.text == "retry at 3")
        #expect(!draft.sending)
    }

    /// Only the keys the design names; anything else stays the terminal's.
    @Test func panelKeysAreOnlyTheNamedCommandChords() {
        func key(_ k: String?, up: Bool = false, cmd: Bool = true, other: Bool = false) -> AgentMapPanelKey? {
            AgentMapPanelKey(command: cmd, otherModifiers: other, key: k, upArrow: up)
        }
        #expect(key("[") == .previousSibling)
        #expect(key("]") == .nextSibling)
        #expect(key("\\") == .cycleWidth)
        #expect(key(nil, up: true) == .dispatcher)
        #expect(key("[", cmd: false) == nil)
        #expect(key("]", other: true) == nil)  // ⌃⌘] is the chain-tab shortcut
        #expect(key("k") == nil)
        #expect(AgentMapPanelWidth.peek.next == .work && AgentMapPanelWidth.focus.next == .peek)
    }
}
