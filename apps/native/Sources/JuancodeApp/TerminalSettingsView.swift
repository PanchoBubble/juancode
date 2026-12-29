// Settings → Terminal pane: the floating editor's renderer and selection behaviour.
// Surfaced via the standard ⌘, window. The Metal toggle (juancode-epmq) applies live.

import SwiftUI

struct TerminalSettingsView: View {
    @State private var metal = TerminalRenderer.shared.metalEnabled
    @State private var copyOnSelect = UserDefaults.standard
        .object(forKey: "terminal.copyOnSelect") as? Bool ?? true

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Terminal").font(.headline)
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            Divider()

            VStack(alignment: .leading, spacing: 12) {
                Toggle("GPU rendering (Metal)", isOn: $metal)
                    .onChange(of: metal) { _, on in
                        TerminalRenderer.shared.setMetalEnabled(on)
                    }
                Text("Applies to the floating file editor. Session terminals and shells are always "
                    + "GPU-rendered. If you see rendering artifacts in the editor, switch it off "
                    + "(applies instantly, no restart).")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Divider().padding(.vertical, 4)

                Toggle("Copy on select", isOn: $copyOnSelect)
                    .onChange(of: copyOnSelect) { _, on in
                        UserDefaults.standard.set(on, forKey: "terminal.copyOnSelect")
                    }
                Text("Selecting text in a terminal copies it to the clipboard "
                    + "automatically, iTerm-style.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(16)

            Spacer()
        }
        .frame(width: 520, height: 560)
    }
}
