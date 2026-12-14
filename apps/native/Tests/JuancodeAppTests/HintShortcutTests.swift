import SwiftUI
import Testing
@testable import JuancodeApp

@Suite struct HintShortcutTests {
    @MainActor @Test func unboundMenuCommandsDoNotInstallSpaceOrPlainTyping() {
        let shortcuts = Shortcuts()
        for action in ShortcutAction.allCases where !shortcuts.binding(for: action).isBound {
            #expect(shortcuts.keyboardShortcut(for: action) == nil)
        }
        let action = ShortcutAction.githubView
        let original = shortcuts.binding(for: action)
        defer { shortcuts.setBinding(original, for: action) }
        for binding in [KeyBinding(key: ""), KeyBinding(key: "", command: true),
                        KeyBinding(key: "space"), KeyBinding(key: "a")] {
            shortcuts.setBinding(binding, for: action)
            #expect(shortcuts.keyboardShortcut(for: action) == nil)
        }
        shortcuts.setBinding(KeyBinding(key: "a", command: true, shift: true), for: action)
        #expect(shortcuts.keyboardShortcut(for: action)?.key == KeyEquivalent("a"))
        #expect(shortcuts.keyboardShortcut(for: action)?.modifiers == [.command, .shift])
        #expect(shortcuts.keyboardShortcut(for: .agentsAtWork) == nil)
    }

    @Test func defaultIsControlFAndNoOtherDefaultUsesIt() {
        let binding = ShortcutAction.hintMode.defaultBinding
        #expect(binding == KeyBinding(key: "f", control: true))
        #expect(binding.isBound)
        // A factory default must never collide with another one, or one of the two
        // would silently lose its key.
        let sharing = ShortcutAction.allCases.filter { $0.defaultBinding == binding }
        #expect(sharing == [.hintMode])
    }

    @Test func hintShortcutIsNotAFixedKey() {
        #expect(!FixedShortcut.all.contains { $0.binding == ShortcutAction.hintMode.defaultBinding })
    }
}
