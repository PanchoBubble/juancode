import AppKit
import Testing
@testable import JuancodeApp

/// Pop out (juancode-l4im.25): one surface owns a session's grid at a time, so a keystroke
/// reaches the session through exactly one terminal, and the window is made once.
@MainActor @Suite struct SessionPopOutTests {
    private func surfaces(taking id: String, _ popOuts: SessionPopOuts, mapPanelHost: String?) -> [TerminalSurfaceOwner] {
        TerminalSurfaceOwner.allCases.filter { popOuts.owner(of: id, mapPanelHost: mapPanelHost) == $0 }
    }

    @Test func popOutMovesTheGridToOneWindowAndClosingReturnsIt() {
        let popOuts = SessionPopOuts()
        var made: [NSWindow] = []
        let make = { () -> NSWindow in
            let w = NSWindow(contentRect: .init(x: 0, y: 0, width: 200, height: 100),
                             styleMask: [.titled, .closable], backing: .buffered, defer: true)
            made.append(w)
            return w
        }
        // The panel hosts it: the panel alone.
        #expect(surfaces(taking: "s-19", popOuts, mapPanelHost: "s-19") == [.mapPanel])

        popOuts.popOut("s-19", make: make)
        popOuts.popOut("s-19", make: make)  // a second click only brings it forward
        #expect(made.count == 1)
        // The panel shows its placeholder, so it stops hosting; either way the window owns.
        #expect(surfaces(taking: "s-19", popOuts, mapPanelHost: "s-19") == [.window])
        #expect(surfaces(taking: "s-19", popOuts, mapPanelHost: nil) == [.window])
        // Other sessions are untouched.
        #expect(surfaces(taking: "s-20", popOuts, mapPanelHost: nil) == [.pool])

        made[0].close()  // closing the window brings it back
        #expect(popOuts.poppedOut.isEmpty)
        #expect(surfaces(taking: "s-19", popOuts, mapPanelHost: "s-19") == [.mapPanel])
        #expect(surfaces(taking: "s-19", popOuts, mapPanelHost: nil) == [.pool])
    }

    @Test func bringBackClosesTheWindow() {
        let popOuts = SessionPopOuts()
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 200, height: 100),
                              styleMask: [.titled, .closable], backing: .buffered, defer: true)
        popOuts.popOut("s-7") { window }
        #expect(window.isVisible)
        popOuts.bringBack("s-7")
        #expect(!window.isVisible)
        #expect(popOuts.owner(of: "s-7", mapPanelHost: nil) == .pool)
    }
}
