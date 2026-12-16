import AppKit
import SwiftUI
import Testing
@testable import JuancodeApp

@Suite @MainActor struct MultilineSubmitTests {
    @Test func returnSendsAndShiftReturnReplacesSelectionWithNewline() {
        let editor = NSTextView()
        editor.string = "first middle last"
        editor.setSelectedRange(NSRange(location: 5, length: 8))
        var sends = 0

        _ = handleMultilineReturn(.shift, editor: editor, onReturn: true) { sends += 1 }
        #expect(editor.string == "first\nlast")
        #expect(editor.selectedRange().location == 6)
        #expect(sends == 0)

        _ = handleMultilineReturn([], editor: editor, onReturn: true) { sends += 1 }
        #expect(editor.string == "first\nlast")
        #expect(sends == 1)
    }

    @Test func markedTextLeavesReturnAndShiftReturnToTheInputMethod() {
        let editor = NSTextView()
        editor.setMarkedText("候補", selectedRange: NSRange(location: 2, length: 0),
                             replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(editor.hasMarkedText())
        for modifiers: EventModifiers in [[], .shift] {
            let result = handleMultilineReturn(modifiers, editor: editor, onReturn: true) {
                Issue.record("Return submitted an active IME composition")
            }
            if case .handled = result { Issue.record("Return was consumed during IME composition") }
        }
        #expect(editor.string == "候補")
        #expect(editor.hasMarkedText())
    }

    @Test func launchFormsStillRequireCommandReturn() {
        let editor = NSTextView()
        var launches = 0
        _ = handleMultilineReturn([], editor: editor, onReturn: false) { launches += 1 }
        #expect(editor.string == "\n")
        #expect(launches == 0)

        _ = handleMultilineReturn(.command, editor: editor, onReturn: false) { launches += 1 }
        #expect(launches == 1)
    }
}
