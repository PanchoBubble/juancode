import Testing
import JuancodeWire
@testable import JuancodeCore

/// juancode-rqks: a design whose author is gone must not default to an unrelated session.
@Suite struct DesignChatRecipientTests {
    @Test func followsRepeatedHandoversAndRejectsCycles() {
        let links = ["author": "next", "next": "latest"]
        #expect(DesignChatRecipient.resolve(origin: "author") { links[$0] } == "latest")
        #expect(DesignChatRecipient.resolve(origin: "missing") { links[$0] } == "missing")
        #expect(DesignChatRecipient.resolve(origin: nil) { links[$0] } == nil)
        #expect(DesignChatRecipient.resolve(origin: "author") { _ in "author" } == nil)
    }

}
