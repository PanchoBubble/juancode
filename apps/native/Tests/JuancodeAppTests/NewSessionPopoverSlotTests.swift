import Foundation
import Testing

@testable import JuancodeApp

@Suite struct NewSessionPopoverSlotTests {
    @Test func headerClaimsItsOwnAskOnce() {
        var slot = NewSessionPopoverSlot()
        _ = slot.ask(project: "/a")
        let other = slot.claim(for: "/b")
        let own = slot.claim(for: "/a")
        let again = slot.claim(for: "/a")
        #expect(!other)
        #expect(own)
        #expect(!again)
    }

    @Test func unclaimedAskExpiresIntoTheSheetFallback() {
        var slot = NewSessionPopoverSlot()
        let id = slot.ask(project: "/a")
        let fellBack = slot.expire(id)
        #expect(fellBack)
        #expect(slot.pending == nil)
    }

    @Test func claimedOrSupersededAskDoesNotFallBack() {
        var slot = NewSessionPopoverSlot()
        let first = slot.ask(project: "/a")
        let second = slot.ask(project: "/a")
        let staleFallsBack = slot.expire(first)
        let claimed = slot.claim(for: "/a")
        let claimedFallsBack = slot.expire(second)
        #expect(!staleFallsBack)
        #expect(claimed)
        #expect(!claimedFallsBack)
    }
}
