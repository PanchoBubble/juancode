import AppKit
import SwiftUI
import Testing
import GhosttyTerminal
import JuancodeClient
import JuancodeCore
import JuancodeWire
@testable import JuancodeApp

/// "Open in editor" goes to the one floating editor: the running process is reused or left
/// alone, never dropped, and a ⌘-clicked path resolves to its file and line.
@MainActor @Suite(.serialized) struct EditorOverlayRoutingTests {
    private func meta(_ id: String, cwd: String) -> SessionMeta {
        SessionMeta(id: id, provider: .codex, cwd: cwd, title: id, status: .running, exitCode: nil,
                    createdAt: 1, updatedAt: 1, cliSessionId: "cli-\(id)", skipPermissions: false,
                    worktreePath: nil, usage: nil)
    }

    @Test func aSecondFileGoesToTheSameEditorWhichIsNeverKilled() throws {
        _ = NSApplication.shared
        let rows = [meta("a", cwd: "/tmp/givn7-a"), meta("b", cwd: "/tmp/givn7-b")]
        let core = FakeOracleCore(rows, liveIds: ["a", "b"], capabilities: [CoreCapability.editor.rawValue])
        core.editors.withLock { $0 = [] }
        let app = AppModel(core: core)
        app.sessions = rows
        app.showingAgentMap = true
        app.agentMapLastSession = "a"
        func editors() -> [FakeShell] { core.editors.withLock { $0 ?? [] } }

        app.openEditorOverlay("a", file: "src/x.swift", line: 7)
        #expect(app.editing?.root == "/tmp/givn7-a" && app.showingAgentMap, "\(app.errorMessage ?? "-") \(app.editing?.root ?? "nil")")
        app.openEditorOverlay("b", file: "y.swift", line: 3)
        let editor = try #require(editors().first)
        #expect(editors().count == 1 && app.editing?.sessionId == "b" && app.editing?.file == "y.swift")
        #expect(editor.typed.contains(":drop +3 /tmp/givn7-b/y.swift\r"))

        app.openEditorOverlay("a", file: "../escape")
        #expect(app.errorMessage != nil && app.editing?.file == "y.swift")

        // Back asks vim to quit (it prompts about unsaved text); the editor stays until it exits.
        app.requestEditorClose()
        #expect(editor.typed.hasSuffix(":confirm qa\r") && app.editing != nil)
        app.closeEditorOverlay(try #require(app.editing).id)
        #expect(app.editing == nil && !editor.killed.withLock { $0 })
    }

    @Test func aCommandClickedPathOpensThatFileAndLine() async throws {
        guard TerminalBackend.shared.useGhostty else { return }
        _ = NSApplication.shared
        let shell = FakeShell(cwd: "/tmp")
        let pty = EphemeralPty(id: UUID().uuidString, backend: shell)
        pty.receive(Array("see src/one.swift:12 and src/two.swift:34 here\r\nplain words\r\nlib/three.rs:5\r\n".utf8))
        let window = NSWindow(contentRect: CGRect(x: -10000, y: -10000, width: 700, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: GhosttyEphemeral(pty: pty, isEditor: false, onExit: {}))
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }
        func terminal(_ view: NSView) -> GhosttyHostView? {
            (view as? GhosttyHostView) ?? view.subviews.lazy.compactMap(terminal).first
        }

        var hits: [String] = []
        for _ in 0..<40 where hits.count < 3 {
            await Nap.ms(100)
            guard let tv = terminal(host)?.terminal else { continue }
            hits = []
            for y in stride(from: 2.0, to: tv.bounds.height, by: 6) {
                for x in stride(from: 2.0, to: tv.bounds.width, by: 6) {
                    let point = tv.convert(NSPoint(x: x, y: tv.bounds.height - y), to: nil)
                    _ = openGhosttyClick(in: tv, at: point, ref: nil) { path, line in
                        let hit = "\(path):\(line ?? 0)"
                        if !hits.contains(hit) { hits.append(hit) }
                    }
                }
            }
        }
        #expect(hits == ["src/one.swift:12", "src/two.swift:34", "lib/three.rs:5"])
    }
}
