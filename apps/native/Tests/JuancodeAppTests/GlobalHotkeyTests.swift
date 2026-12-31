import AppKit
import Carbon.HIToolbox
import XCTest
@testable import JuancodeApp

@MainActor
private final class FakeRegistrar: HotKeyRegistrar {
    var owner: String?
    var refuses = false
    var hotKeys: [UInt32: (code: Int, modifiers: Int, press: () -> Void)] = [:]
    /// The assistant's and Finder's hot keys.
    var held: (code: Int, modifiers: Int, press: () -> Void)? { hotKeys[1] }
    var desktop: (code: Int, modifiers: Int, press: () -> Void)? { hotKeys[2] }

    func keyCode(for key: String) -> Int? { key == "space" ? kVK_Space : 0 }
    func systemShortcut(keyCode: Int, modifiers: Int) -> String? { owner }
    func register(id: UInt32, keyCode: Int, modifiers: Int, onPress: @escaping () -> Void) -> Bool {
        guard !refuses else { return false }
        hotKeys[id] = (keyCode, modifiers, onPress)
        return true
    }
    func unregisterAll() { hotKeys = [:] }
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
        var pressed: [ShortcutAction] = []
        hotkey.start(Shortcuts(defaults: defaults)) { pressed.append($0) }
        XCTAssertEqual(hotkey.status(.globalAssistant), .usedBySystem("Spotlight"))
        XCTAssertNil(registrar.held)

        registrar.owner = nil
        center.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        XCTAssertEqual(hotkey.status(.globalAssistant), .active)
        XCTAssertEqual(registrar.held?.code, kVK_Space)
        XCTAssertEqual(registrar.held?.modifiers, cmdKey)
        registrar.held?.press()
        registrar.desktop?.press()
        XCTAssertEqual(pressed, [.globalAssistant, .openDesktop])
        XCTAssertEqual(registrar.desktop?.modifiers, cmdKey | shiftKey)

        registrar.owner = "Spotlight"
        center.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        XCTAssertNil(registrar.held)
    }

    func testRebindingAndTurningOffApplyAtOnceAndSurviveRelaunch() {
        let registrar = FakeRegistrar()
        let shortcuts = Shortcuts(defaults: defaults)
        let hotkey = GlobalHotkey(registrar: registrar, center: NotificationCenter())
        hotkey.start(shortcuts) { _ in }

        shortcuts.setBinding(KeyBinding(key: "space", shift: true, option: true), for: .globalAssistant)
        XCTAssertEqual(registrar.held?.modifiers, shiftKey | optionKey)
        XCTAssertEqual(Shortcuts(defaults: defaults).binding(for: .globalAssistant),
                       KeyBinding(key: "space", shift: true, option: true))

        shortcuts.setBinding(KeyBinding(key: "", command: true), for: .globalAssistant)
        XCTAssertNil(registrar.held)
        XCTAssertNotNil(registrar.desktop)
        XCTAssertEqual(hotkey.status(.globalAssistant), .off)
        XCTAssertFalse(Shortcuts(defaults: defaults).binding(for: .globalAssistant).isBound)

        registrar.refuses = true
        shortcuts.reset(.globalAssistant)
        XCTAssertEqual(hotkey.status(.globalAssistant), .refused)
    }

    func testAChordTheUserGaveAnotherCommandIsNotTakenGlobally() {
        let registrar = FakeRegistrar()
        let shortcuts = Shortcuts(defaults: defaults)
        shortcuts.setBinding(KeyBinding(key: "space", command: true), for: .jumpPalette)
        GlobalHotkey(registrar: registrar, center: NotificationCenter()).start(shortcuts) { _ in }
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
