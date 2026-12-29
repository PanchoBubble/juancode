import AppKit
import Carbon.HIToolbox
import XCTest
@testable import JuancodeApp

@MainActor
private final class FakeRegistrar: HotKeyRegistrar {
    var owner: String?
    var refuses = false
    var held: (code: Int, modifiers: Int)?
    var press: () -> Void = {}

    func keyCode(for key: String) -> Int? { key == "space" ? kVK_Space : 0 }
    func systemShortcut(keyCode: Int, modifiers: Int) -> String? { owner }
    func register(keyCode: Int, modifiers: Int, onPress: @escaping () -> Void) -> Bool {
        guard !refuses else { return false }
        held = (keyCode, modifiers)
        press = onPress
        return true
    }
    func unregister() { held = nil }
}

@MainActor
final class GlobalHotkeyTests: XCTestCase {
    private let suite = "juancode.hotkey.tests"
    private var defaults: UserDefaults!

    override func setUp() async throws {
        defaults = UserDefaults(suiteName: suite)
        defaults.removePersistentDomain(forName: suite)
    }

    override func tearDown() async throws { defaults.removePersistentDomain(forName: suite) }

    func testSystemConflictHoldsNothingUntilFreedAndRechecksOnActivation() {
        let registrar = FakeRegistrar(), center = NotificationCenter()
        registrar.owner = "Spotlight"
        let hotkey = GlobalHotkey(registrar: registrar, center: center)
        var presses = 0
        hotkey.start(Shortcuts(defaults: defaults)) { presses += 1 }
        XCTAssertEqual(hotkey.status, .usedBySystem("Spotlight"))
        XCTAssertNil(registrar.held)

        registrar.owner = nil
        center.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        XCTAssertEqual(hotkey.status, .active)
        XCTAssertEqual(registrar.held?.code, kVK_Space)
        XCTAssertEqual(registrar.held?.modifiers, cmdKey)
        registrar.press()
        XCTAssertEqual(presses, 1)

        registrar.owner = "Spotlight"
        center.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        XCTAssertNil(registrar.held)
    }

    func testRebindingAndTurningOffApplyAtOnceAndSurviveRelaunch() {
        let registrar = FakeRegistrar()
        let shortcuts = Shortcuts(defaults: defaults)
        let hotkey = GlobalHotkey(registrar: registrar, center: NotificationCenter())
        hotkey.start(shortcuts) {}

        shortcuts.setBinding(KeyBinding(key: "space", shift: true, option: true), for: .globalAssistant)
        XCTAssertEqual(registrar.held?.modifiers, shiftKey | optionKey)
        XCTAssertEqual(Shortcuts(defaults: defaults).binding(for: .globalAssistant),
                       KeyBinding(key: "space", shift: true, option: true))

        shortcuts.setBinding(KeyBinding(key: "", command: true), for: .globalAssistant)
        XCTAssertNil(registrar.held)
        XCTAssertEqual(hotkey.status, .off)
        XCTAssertFalse(Shortcuts(defaults: defaults).binding(for: .globalAssistant).isBound)

        registrar.refuses = true
        shortcuts.reset(.globalAssistant)
        XCTAssertEqual(hotkey.status, .refused)
    }

    func testAChordTheUserGaveAnotherCommandIsNotTakenGlobally() {
        let registrar = FakeRegistrar()
        let shortcuts = Shortcuts(defaults: defaults)
        shortcuts.setBinding(KeyBinding(key: "space", command: true), for: .jumpPalette)
        GlobalHotkey(registrar: registrar, center: NotificationCenter()).start(shortcuts) {}
        XCTAssertNil(registrar.held)
    }

    func testSystemShortcutMatchingAndNaming() {
        func entry(_ enabled: Bool, _ modifiers: Int) -> [String: Any] {
            [kHISymbolicHotKeyEnabled as String: enabled, kHISymbolicHotKeyCode as String: kVK_Space,
             kHISymbolicHotKeyModifiers as String: modifiers]
        }
        func name(_ entries: [[String: Any]], _ spotlight: [String: Any]? = nil) -> String? {
            systemShortcutName(keyCode: kVK_Space, modifiers: cmdKey, entries: entries, spotlight: spotlight)
        }
        XCTAssertEqual(name([entry(true, cmdKey)]), "Spotlight")
        XCTAssertNil(name([entry(false, cmdKey), entry(true, cmdKey | optionKey)]))
        // Spotlight turned off or moved, something else on ⌘Space.
        XCTAssertEqual(name([entry(true, cmdKey)], ["enabled": false]), "a macOS keyboard shortcut")
    }
}
