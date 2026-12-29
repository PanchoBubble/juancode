// The one system-wide shortcut: opens the Assistant from any app.
//
// Carbon's RegisterEventHotKey needs no Accessibility permission, unlike a global
// event monitor or event tap. macOS's own shortcuts (Spotlight on ⌘Space) are only
// ever read here, never changed.

import AppKit
import Carbon.HIToolbox
import Observation

@MainActor
protocol HotKeyRegistrar: AnyObject {
    /// The key producing `key` on the current keyboard layout.
    func keyCode(for key: String) -> Int?
    /// The enabled macOS shortcut on these keys, by name.
    func systemShortcut(keyCode: Int, modifiers: Int) -> String?
    /// Replaces whatever this registrar held. False when macOS refuses.
    func register(keyCode: Int, modifiers: Int, onPress: @escaping () -> Void) -> Bool
    func unregister()
}

@MainActor
@Observable
final class GlobalHotkey {
    enum Status: Equatable {
        case off, active, refused
        case usedBySystem(String)
    }

    private(set) var status = Status.off
    @ObservationIgnored private let registrar: any HotKeyRegistrar
    @ObservationIgnored private let center: NotificationCenter
    @ObservationIgnored private var shortcuts: Shortcuts?
    @ObservationIgnored private var onPress: () -> Void = {}

    init(registrar: any HotKeyRegistrar = CarbonHotKeyRegistrar(), center: NotificationCenter = .default) {
        self.registrar = registrar
        self.center = center
    }

    /// Call once or many times; only the first one counts.
    func start(_ shortcuts: Shortcuts, onPress: @escaping () -> Void) {
        guard self.shortcuts == nil else { return }
        self.shortcuts = shortcuts
        self.onPress = onPress
        shortcuts.didChange = { [weak self] in self?.refresh() }
        // Freeing the keys in System Settings takes effect on the way back here.
        center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        refresh()
    }

    private func refresh() {
        guard let shortcuts else { return }
        registrar.unregister()
        let binding = shortcuts.binding(for: .globalAssistant)
        // Shadowed: the user gave these keys to another command, so leave them to it.
        guard binding.isBound, !shortcuts.isShadowed(.globalAssistant),
              let code = registrar.keyCode(for: binding.key) else { status = .off; return }
        if let owner = registrar.systemShortcut(keyCode: code, modifiers: binding.carbonModifiers) {
            status = .usedBySystem(owner)
        } else {
            let ok = registrar.register(keyCode: code, modifiers: binding.carbonModifiers, onPress: onPress)
            status = ok ? .active : .refused
        }
    }

    static func openKeyboardSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension") else { return }
        NSWorkspace.shared.open(url)
    }
}

extension KeyBinding {
    var carbonModifiers: Int {
        (command ? cmdKey : 0) | (shift ? shiftKey : 0) | (option ? optionKey : 0) | (control ? controlKey : 0)
    }
}

/// `entries` is `CopySymbolicHotKeys`' list; `spotlight` is the user's override of
/// symbolic hotkey 64, absent while Spotlight keeps its default ⌘Space.
func systemShortcutName(keyCode: Int, modifiers: Int, entries: [[String: Any]], spotlight: [String: Any]?) -> String? {
    let mask = cmdKey | shiftKey | optionKey | controlKey | kEventKeyModifierFnMask
    let taken = entries.contains {
        $0[kHISymbolicHotKeyEnabled as String] as? Bool == true
            && $0[kHISymbolicHotKeyCode as String] as? Int == keyCode
            && ($0[kHISymbolicHotKeyModifiers as String] as? Int).map { $0 & mask } == modifiers
    }
    guard taken else { return nil }
    let isSpotlight: Bool
    if let spotlight {
        // [character, key code, NSEvent modifier flags]
        let p = (spotlight["value"] as? [String: Any])?["parameters"] as? [Int] ?? []
        let flags = NSEvent.ModifierFlags(rawValue: UInt(p.count == 3 ? p[2] : 0))
        let held = (flags.contains(.command) ? cmdKey : 0) | (flags.contains(.shift) ? shiftKey : 0)
            | (flags.contains(.option) ? optionKey : 0) | (flags.contains(.control) ? controlKey : 0)
        isSpotlight = spotlight["enabled"] as? Bool == true && p.count == 3 && p[1] == keyCode && held == modifiers
    } else {
        isSpotlight = keyCode == kVK_Space && modifiers == cmdKey
    }
    return isSpotlight ? "Spotlight" : "a macOS keyboard shortcut"
}

@MainActor
final class CarbonHotKeyRegistrar: HotKeyRegistrar {
    private var hotKey: EventHotKeyRef?
    private var handlerInstalled = false
    private var onPress: () -> Void = {}

    func keyCode(for key: String) -> Int? {
        switch key {
        case "space": return kVK_Space
        case "return": return kVK_Return
        default: break
        }
        guard let source = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
              let property = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(property).takeUnretainedValue() as Data
        return data.withUnsafeBytes { raw -> Int? in
            guard let layout = raw.bindMemory(to: UCKeyboardLayout.self).baseAddress else { return nil }
            return (0..<128).first { code in
                var dead: UInt32 = 0, length = 0
                var chars = [UniChar](repeating: 0, count: 4)
                UCKeyTranslate(layout, UInt16(code), UInt16(kUCKeyActionDisplay), 0, UInt32(LMGetKbdType()),
                               OptionBits(kUCKeyTranslateNoDeadKeysMask), &dead, chars.count, &length, &chars)
                return String(utf16CodeUnits: chars, count: length).lowercased() == key
            }
        }
    }

    func systemShortcut(keyCode: Int, modifiers: Int) -> String? {
        var list: Unmanaged<CFArray>?
        guard CopySymbolicHotKeys(&list) == noErr,
              let entries = list?.takeRetainedValue() as? [[String: Any]] else { return nil }
        let overrides = UserDefaults(suiteName: "com.apple.symbolichotkeys")?.dictionary(forKey: "AppleSymbolicHotKeys")
        return systemShortcutName(keyCode: keyCode, modifiers: modifiers, entries: entries,
                                  spotlight: overrides?["64"] as? [String: Any])
    }

    func register(keyCode: Int, modifiers: Int, onPress: @escaping () -> Void) -> Bool {
        unregister()
        self.onPress = onPress
        if !handlerInstalled {
            var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            // The registrar lives as long as the app, so the unretained pointer stays valid.
            handlerInstalled = InstallEventHandler(GetApplicationEventTarget(), { _, _, context in
                guard let context else { return OSStatus(eventNotHandledErr) }
                MainActor.assumeIsolated {
                    Unmanaged<CarbonHotKeyRegistrar>.fromOpaque(context).takeUnretainedValue().onPress()
                }
                return noErr
            }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), nil) == noErr
        }
        guard handlerInstalled else { return false }
        let id = EventHotKeyID(signature: 0x4A43_4F44 /* JCOD */, id: 1)
        return RegisterEventHotKey(UInt32(keyCode), UInt32(modifiers), id, GetApplicationEventTarget(), 0, &hotKey) == noErr
    }

    func unregister() {
        if let hotKey { UnregisterEventHotKey(hotKey) }
        hotKey = nil
    }
}

/// What the global shortcut opens: juancode in front, with the Assistant panel's composer
/// focused. The floating window replaces this body.
@MainActor
func openFromGlobalShortcut(model: AppModel, oracle: OracleModel) {
    NSApp.unhide(nil)
    NSApp.activate(ignoringOtherApps: true)
    if let window = model.hostWindow {
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
    } else {
        // The window was closed: what a Dock click does, so SwiftUI makes a new one.
        _ = NSApp.delegate?.applicationShouldHandleReopen?(NSApp, hasVisibleWindows: false)
    }
    oracle.showAssistant()
    oracle.conversation.draft.focus()
}
