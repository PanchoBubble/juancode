// Settings → Shortcuts pane (juancode-oe4). Lists every rebindable command with
// its current key + modifiers; each is editable (toggle the modifier chips, type
// the key) and resettable to its default. Surfaced via the standard ⌘, window.

import SwiftUI

struct ShortcutSettingsView: View {
    @Environment(Shortcuts.self) private var shortcuts
    @State private var query = ""

    private var filteredActions: [ShortcutAction] {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return ShortcutAction.allCases.filter {
            search.isEmpty || $0.title.localizedStandardContains(search)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Keyboard Shortcuts").font(.headline)
                Spacer()
                Button("Reset All") { shortcuts.resetAll() }
                    .disabled(ShortcutAction.allCases.allSatisfy { shortcuts.isDefault($0) })
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Find a command…", text: $query)
                    .textFieldStyle(.plain)
                    .accessibilityLabel("Find a keyboard shortcut")
                if !query.isEmpty {
                    Button { query = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear shortcut search")
                    .help("Clear search")
                }
            }
            .padding(8)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
            .padding(.horizontal, 16)
            .padding(.bottom, 12)

            Divider()

            ScrollView {
                VStack(spacing: 0) {
                    ForEach(Array(filteredActions.enumerated()), id: \.element.id) { idx, action in
                        ShortcutRow(action: action)
                        if idx < filteredActions.count - 1 { Divider() }
                    }
                    if filteredActions.isEmpty {
                        Text("No matching commands. Try “session”, “terminal”, or “editor”.")
                            .foregroundStyle(.secondary)
                            .padding(24)
                    }
                }
            }

            Divider()
            Text("Type a single letter, “space” or “return”. A shortcut needs at least one modifier.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
        }
        .frame(width: 520, height: 420)
    }
}

private struct ShortcutRow: View {
    @Environment(Shortcuts.self) private var shortcuts
    @Environment(GlobalHotkey.self) private var hotkey
    let action: ShortcutAction

    /// Local mirror of the key field so the user can type "space" without each
    /// keystroke being normalized away; committed on submit / focus loss.
    @State private var keyText = ""
    @FocusState private var keyFocused: Bool

    private var binding: KeyBinding { shortcuts.binding(for: action) }
    private var conflicts: [ShortcutAction] { shortcuts.conflicts(for: action) }
    private var fixedConflicts: [FixedShortcut] { shortcuts.fixedConflicts(for: action) }

    /// What a clash means for this row: whether pressing the chord still runs it.
    private var conflictText: String? {
        if let fixed = fixedConflicts.first {
            return "Same keys as “\(fixed.title)”"
        }
        guard let other = conflicts.first else { return nil }
        if shortcuts.isShadowed(action), let owner = shortcuts.owner(of: binding) {
            return "Inactive — “\(owner.title)” uses \(binding.display)"
        }
        return "Also bound to “\(other.title)” — this one runs"
    }

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(action.title)
                if ShortcutAction.global.contains(action) { globalStatus }
                if let conflictText {
                    Label(conflictText, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                } else if !binding.isBound, !ShortcutAction.global.contains(action) {
                    Text("No modifier — not active")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)

            modChip("⌃", \.control)
            modChip("⌥", \.option)
            modChip("⇧", \.shift)
            modChip("⌘", \.command)

            TextField("key", text: $keyText)
                .frame(width: 44)
                .multilineTextAlignment(.center)
                .textFieldStyle(.roundedBorder)
                .focused($keyFocused)
                .onSubmit { commitKey() }
                .onChange(of: keyFocused) { _, focused in if !focused { commitKey() } }

            Button {
                shortcuts.reset(action)
                keyText = displayKey(shortcuts.binding(for: action).key)
            } label: {
                Image(systemName: "arrow.uturn.backward")
            }
            .buttonStyle(.borderless)
            .help("Reset to default (\(action.defaultBinding.display))")
            .disabled(shortcuts.isDefault(action))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .onAppear { keyText = displayKey(binding.key) }
        .onChange(of: binding.key) { _, key in keyText = displayKey(key) }
    }

    @ViewBuilder private var globalStatus: some View {
        switch hotkey.status(action) {
        case .active:
            caption("Works in any app while juancode is running")
        case .off:
            caption("Off")
        case let .usedBySystem(owner):
            warning("\(binding.display) is used by \(owner)")
            caption(owner == "Spotlight"
                ? "Turn off Keyboard Shortcuts… › Spotlight › Show Spotlight search, or set another key here."
                : "Free it under Keyboard Shortcuts…, or set another key here.")
            Button("Open Keyboard Settings") { GlobalHotkey.openKeyboardSettings() }
                .controlSize(.small)
        case .refused:
            warning("macOS refused \(binding.display); another app may hold it. Set another key here.")
        }
        if binding.isBound {
            Button("Turn Off") {
                var b = binding
                b.key = ""
                shortcuts.setBinding(b, for: action)
            }
            .buttonStyle(.link).font(.caption)
        }
    }

    private func caption(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func warning(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle.fill")
            .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
    }

    private func modChip(_ symbol: String, _ keyPath: WritableKeyPath<KeyBinding, Bool>) -> some View {
        let on = binding[keyPath: keyPath]
        return Button(symbol) {
            var b = binding
            b[keyPath: keyPath].toggle()
            shortcuts.setBinding(b, for: action)
        }
        .buttonStyle(.bordered)
        .tint(on ? .accentColor : nil)
        .frame(width: 32)
    }

    /// "space" shows as "space" in the field; a single char shows uppercased.
    private func displayKey(_ key: String) -> String {
        key == "space" ? "space" : key.uppercased()
    }

    private func commitKey() {
        let trimmed = keyText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normalized: String
        if trimmed == "return" {
            normalized = "return"
        } else if trimmed == "space" || trimmed == " " {
            normalized = "space"
        } else if let last = trimmed.last {
            normalized = String(last)
        } else {
            normalized = ""
        }
        var b = binding
        b.key = normalized
        shortcuts.setBinding(b, for: action)
        keyText = displayKey(normalized)
    }
}
