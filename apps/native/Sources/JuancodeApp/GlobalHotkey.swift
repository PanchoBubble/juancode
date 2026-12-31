// The system-wide shortcuts (`ShortcutAction.global`), live in any app.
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
    /// Holds one more hot key under `id`. False when macOS refuses.
    func register(id: UInt32, keyCode: Int, modifiers: Int, onPress: @escaping () -> Void) -> Bool
    func unregisterAll()
}

@MainActor
@Observable
final class GlobalHotkey {
    enum Status: Equatable {
        case off, active, refused
        case usedBySystem(String)
    }

    private var statuses: [ShortcutAction: Status] = [:]
    @ObservationIgnored private let registrar: any HotKeyRegistrar
    @ObservationIgnored private let center: NotificationCenter
    @ObservationIgnored private var shortcuts: Shortcuts?
    @ObservationIgnored private var onPress: (ShortcutAction) -> Void = { _ in }

    init(registrar: any HotKeyRegistrar = CarbonHotKeyRegistrar(), center: NotificationCenter = .default) {
        self.registrar = registrar
        self.center = center
    }

    /// Call once or many times; only the first one counts.
    func start(_ shortcuts: Shortcuts, onPress: @escaping (ShortcutAction) -> Void) {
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

    func status(_ action: ShortcutAction) -> Status { statuses[action] ?? .off }

    private func refresh() {
        guard let shortcuts else { return }
        registrar.unregisterAll()
        for (index, action) in ShortcutAction.global.enumerated() {
            statuses[action] = register(action, id: UInt32(index + 1), shortcuts)
        }
    }

    private func register(_ action: ShortcutAction, id: UInt32, _ shortcuts: Shortcuts) -> Status {
        let binding = shortcuts.binding(for: action)
        // Shadowed: the user gave these keys to another command, so leave them to it.
        guard binding.isBound, !shortcuts.isShadowed(action),
              let code = registrar.keyCode(for: binding.key) else { return .off }
        if let owner = registrar.systemShortcut(keyCode: code, modifiers: binding.carbonModifiers) {
            return .usedBySystem(owner)
        }
        let ok = registrar.register(id: id, keyCode: code, modifiers: binding.carbonModifiers) { [onPress] in
            onPress(action)
        }
        return ok ? .active : .refused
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
    private var hotKeys: [UInt32: (ref: EventHotKeyRef, onPress: () -> Void)] = [:]
    private var handlerInstalled = false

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

    func register(id: UInt32, keyCode: Int, modifiers: Int, onPress: @escaping () -> Void) -> Bool {
        if !handlerInstalled {
            var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            // The registrar lives as long as the app, so the unretained pointer stays valid.
            handlerInstalled = InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
                var pressed = EventHotKeyID()
                guard let context, GetEventParameter(
                    event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                    MemoryLayout<EventHotKeyID>.size, nil, &pressed) == noErr
                else { return OSStatus(eventNotHandledErr) }
                let id = pressed.id
                MainActor.assumeIsolated {
                    Unmanaged<CarbonHotKeyRegistrar>.fromOpaque(context).takeUnretainedValue().hotKeys[id]?.onPress()
                }
                return noErr
            }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), nil) == noErr
        }
        guard handlerInstalled else { return false }
        let hotKeyID = EventHotKeyID(signature: 0x4A43_4F44 /* JCOD */, id: id)
        var ref: EventHotKeyRef?
        guard RegisterEventHotKey(UInt32(keyCode), UInt32(modifiers), hotKeyID, GetApplicationEventTarget(), 0, &ref) == noErr,
              let ref else { return false }
        hotKeys[id] = (ref, onPress)
        return true
    }

    func unregisterAll() {
        for hotKey in hotKeys.values { UnregisterEventHotKey(hotKey.ref) }
        hotKeys = [:]
    }
}
