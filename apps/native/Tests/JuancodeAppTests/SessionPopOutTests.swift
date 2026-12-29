import AppKit
import Testing
@testable import JuancodeApp

/// Pop out (juancode-l4im.25): a popped-out session is recorded as
/// such until its window closes, and the window is made once.
@MainActor @Suite struct SessionPopOutTests {
    @Test func popOutMovesTheGridToOneWindowAndClosingReturnsIt() {
        let popOuts = SessionPopOuts()
        var made: [NSWindow] = []
        let make = { () -> NSWindow in
            let w = NSWindow(contentRect: .init(x: 0, y: 0, width: 200, height: 100),
                             styleMask: [.titled, .closable], backing: .buffered, defer: true)
            made.append(w)
            return w
        }
        popOuts.popOut("s-19", make: make)
        popOuts.popOut("s-19", make: make)  // a second click only brings it forward
        #expect(made.count == 1)
        // Only that session moved out; the panel shows its placeholder for it.
        #expect(popOuts.poppedOut == ["s-19"])

        made[0].close()  // closing the window brings it back
        #expect(popOuts.poppedOut.isEmpty)
    }

    @Test func bringBackClosesTheWindow() {
        let popOuts = SessionPopOuts()
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 200, height: 100),
                              styleMask: [.titled, .closable], backing: .buffered, defer: true)
        popOuts.popOut("s-7") { window }
        #expect(window.isVisible)
        popOuts.bringBack("s-7")
        #expect(!window.isVisible)
        #expect(popOuts.poppedOut.isEmpty)
    }
}
