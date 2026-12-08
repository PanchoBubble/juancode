import Testing
@testable import JuancodeApp

@Suite struct SessionKeyGateTests {
    typealias K = SessionKeyGate.Keyboard
    let free = K(mainWindowIsKey: true, sheetAttached: false, editingText: false)

    @Test func closeActsOnlyWhenTheMainWindowOwnsTheKeyboard() {
        #expect(SessionKeyGate.closesSession(free))
        #expect(!SessionKeyGate.closesSession(K(mainWindowIsKey: false, sheetAttached: false, editingText: false)))
        #expect(!SessionKeyGate.closesSession(K(mainWindowIsKey: true, sheetAttached: true, editingText: false)))
        #expect(!SessionKeyGate.closesSession(K(mainWindowIsKey: true, sheetAttached: false, editingText: true)))
    }

    @Test func deleteAlsoNeedsTheSessionsPanelFocused() {
        #expect(SessionKeyGate.deletesSession(free, focused: .sessions))
        #expect(!SessionKeyGate.deletesSession(free, focused: nil))
        #expect(!SessionKeyGate.deletesSession(free, focused: .chains))
        #expect(!SessionKeyGate.deletesSession(K(mainWindowIsKey: true, sheetAttached: false, editingText: true), focused: .sessions))
        #expect(!SessionKeyGate.deletesSession(K(mainWindowIsKey: false, sheetAttached: false, editingText: false), focused: .sessions))
    }
}
