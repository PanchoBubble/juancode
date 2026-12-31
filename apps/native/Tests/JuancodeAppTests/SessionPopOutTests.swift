import AppKit
import Testing
@testable import JuancodeApp

/// Pop out (juancode-l4im.25): a popped-out session is recorded as
/// such until its window closes, and the window is made once.
@MainActor @Suite struct SessionPopOutTests {
    init() { _ = NSApplication.shared }

    @Test func answerAllReleasesOnSelectionChangeAndClose() {
        let hosts = SessionPopOuts()
        hosts.answerAllSession = "a"
        #expect(hosts.owner(of: "a") == .answerAll)
        hosts.popOut("a") { fatalError("Answer all already owns this session") }
        hosts.answerAllSession = "b"
        #expect(hosts.owner(of: "a") == .map)
        #expect(hosts.owner(of: "b") == .answerAll)
        hosts.answerAllSession = nil
        #expect(hosts.owner(of: "b") == .map)
    }

    @Test func terminalRequiresAClickBeforeTakingSheetKeys() throws {
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 200, height: 100),
                              styleMask: [.titled], backing: .buffered, defer: true)
        let terminal = PooledTerminalView(frame: window.contentView!.bounds)
        terminal.clickOnly = true
        window.contentView!.addSubview(terminal)
        window.makeFirstResponder(terminal)
        #expect(window.firstResponder !== terminal)
        let click = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: .zero,
            modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
            eventNumber: 1, clickCount: 1, pressure: 1))
        terminal.mouseDown(with: click)
        #expect(window.firstResponder === terminal)
        for code: UInt16 in [36, 53, 48, 123, 124, 125, 126] {
            let key = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: 1, windowNumber: window.windowNumber, context: nil, characters: "",
                charactersIgnoringModifiers: "", isARepeat: true, keyCode: code))
            #expect(terminal.performKeyEquivalent(with: key))
        }
        window.makeFirstResponder(nil)
        terminal.clickOnly = false
        #expect(terminal.acceptsFirstResponder)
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
        popOuts.popOut("s-19", make: make)
        popOuts.popOut("s-19", make: make)  // a second click only brings it forward
        #expect(made.count == 1)
        // Only that session moved out; the panel shows its placeholder for it.
        #expect(popOuts.poppedOut == ["s-19"])

        popOuts.answerAllSession = "s-19"
        #expect(popOuts.owner(of: "s-19") == .popOut)
        popOuts.answerAllSession = nil
        #expect(popOuts.owner(of: "s-19") == .popOut)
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
