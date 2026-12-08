import AppKit

/// When ⌘W and ⌘⌫ act on the selected session instead of keeping their usual meaning
/// (juancode-i2hv.6). Both only act while the main window itself has the keyboard:
/// no sheet, alert or popover up and no text being edited, so typing in the rename
/// alert, the sidebar filter or a prompt keeps ⌘⌫ as "delete to line start" and ⌘W
/// as the window's Close.
enum SessionKeyGate {
    struct Keyboard: Equatable {
        /// The key window is the main window (a sheet, alert or popover is its own window).
        var mainWindowIsKey: Bool
        var sheetAttached: Bool
        /// A text field or text view is first responder.
        var editingText: Bool

        @MainActor
        static func keyboard(main window: NSWindow?) -> Keyboard {
            Keyboard(mainWindowIsKey: window != nil && NSApp.keyWindow === window,
                     sheetAttached: window?.attachedSheet != nil || NSApp.modalWindow != nil,
                     editingText: NSApp.keyWindow?.firstResponder is NSText)
        }
    }

    /// The assistant chat's composer holds focus whenever a chat is open, so ⌘W there
    /// closes the chat instead of being swallowed as text editing (oracle-9xd).
    static func closesSession(_ keyboard: Keyboard, inAssistantComposer: Bool = false) -> Bool {
        keyboard.mainWindowIsKey && !keyboard.sheetAttached && (!keyboard.editingText || inAssistantComposer)
    }

    /// ⌘⌫ also needs the sessions panel focused: in a terminal it is the pty's "delete line".
    static func deletesSession(_ keyboard: Keyboard, focused: PanelFocusTarget?) -> Bool {
        closesSession(keyboard) && focused == .sessions
    }

}
