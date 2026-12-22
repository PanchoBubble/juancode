import AppKit
import SwiftUI
import Testing
import JuancodeCore
@testable import JuancodeApp

/// Renders the notes section and every modal state to PNGs, to compare with
/// designs/chain-notes-modal.fig. Off unless both variables are set:
/// JUANCODE_NOTES_SNAPSHOTS=<out dir> JUANCODE_CHAIN_NOTES_DIR=<empty scratch dir>.
@MainActor struct NotesModalCaptureTests {
    private func meta(_ id: String, _ title: String, after: String? = nil) -> SessionMeta {
        SessionMeta(id: id, provider: .codex, cwd: "/tmp/juancode", title: title, status: .exited, exitCode: 0,
                    createdAt: 1, updatedAt: 1, cliSessionId: "cli-\(id)", skipPermissions: false,
                    worktreePath: nil, usage: nil, successorOf: after)
    }

    @Test func captureEveryState() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let out = env["JUANCODE_NOTES_SNAPSHOTS"], let dir = env["JUANCODE_CHAIN_NOTES_DIR"] else { return }
        _ = NSApplication.shared
        NSApp.appearance = NSAppearance(named: .darkAqua)
        for path in [out, dir] { try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true) }

        var day = DateComponents(year: 2026, month: 12, day: 15)
        func at(_ hour: Int, _ minute: Int) -> Int {
            day.hour = hour; day.minute = minute
            return Int(Calendar.current.date(from: day)!.timeIntervalSince1970 * 1000)
        }
        let long = "juancode-7vwn.1 (work-queue design) v2 ready for review: designs/work-queue-astra-v2.fig and seven previews. "
            + "Single resizable 288pt left Work queue, 26pt rows, 11–13pt labels, 20+ desktop rows, pinned Assistant; main remains "
            + "terminal or plain O chat. Frames cover expanded/collapsed Work, projects, History with real terminal capture, goal "
            + "entry, O coordination, compact 1000×680. pnpm check passed. Original designs preserved."
        func note(_ h: Int, _ m: Int, _ author: String, _ kind: String, _ text: String,
                  name: String? = nil, attachments: [ChainNoteAttachment]? = nil) -> ChainNote {
            ChainNote(at: at(h, m), author: author, authorName: name, kind: kind, text: text, attachments: attachments)
        }
        let deleted = note(11, 24, "gone", "handoff", "juancode-qhgh.8 (output inbox and Needs you rail) " + long,
                           name: "Implement juancode-qhgh.8", attachments: [
                               .init(kind: "image", ref: "/tmp/output-rail.png"), .init(kind: "image", ref: "/tmp/reply-recorded.png"),
                               .init(kind: "ticket", ref: "juancode-sjyg"),
                           ])
        let ended = note(11, 25, "queue", "note", long)
        let handed = note(11, 27, "route", "note", "juancode-7vwn.2 (epic-map design): turn 9 complete, all eight pins addressed. " + long)
        let mine = note(11, 40, "you", "note", "Keep the Assistant pinned while the queue scrolls.")
        let notes = [note(9, 0, "lead", "summary", "Planning."), deleted, ended, handed, mine,
                     note(17, 21, "lead", "summary", "juancode-qhgh (workspace) complete. 17/17 closed in one round each, main through 6e7fdf07. No open work.")]
        let encoder = JSONEncoder()
        let lines = try notes.map { String(decoding: try encoder.encode($0), as: UTF8.self) + "\n" }.joined()
        try lines.write(to: #require(ChainNotes.file(chainId: "work")), atomically: true, encoding: .utf8)

        let sessions = [meta("lead", "Redesign task-oriented map UI"), meta("queue", "Review work queue design"),
                        meta("route", "Review work-routing design"),
                        meta("next", "Await owner design feedback", after: "route")]
        let chain = Chain(slug: "work", name: "Work queue and epic map · design review", members: [
            .init(kind: .session, ref: "lead", role: "orchestrator"), .init(kind: .session, ref: "queue"),
        ])
        let blank = Chain(slug: "blank", name: "Restore sessions", members: [.init(kind: .session, ref: "queue")])
        let app = AppModel(core: FakeOracleCore(sessions, chains: [chain, blank]))
        app.sessions = sessions
        for _ in 0..<100 where app.chains["work"] == nil { await Nap.ms(10) }

        func capture(_ name: String, _ size: CGSize, _ view: some View) async throws {
            let window = NSWindow(contentRect: CGRect(origin: CGPoint(x: -10000, y: -10000), size: size),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let host = NSHostingView(rootView: view.environment(app).environment(\.colorScheme, .dark))
            window.contentView = host
            window.orderBack(nil)
            defer { window.close() }
            await Nap.ms(700)
            host.layoutSubtreeIfNeeded()
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            try #require(bitmap.representation(using: .png, properties: [:]))
                .write(to: URL(fileURLWithPath: out).appendingPathComponent(name + ".png"))
        }
        let modal = CGSize(width: 1080, height: 700)
        func open(_ note: ChainNote, draft: String? = nil) -> NotesModal {
            NotesModal(target: NotesModalTarget(chainSlug: "work", noteId: note.id), draft: draft)
        }
        try await capture("browse", modal, open(ended))
        try await capture("handed-over", modal, open(handed))
        try await capture("writer-gone", modal, open(deleted))
        try await capture("yours", modal, open(mine))
        try await capture("composer", modal, open(ended, draft: "Do the 20+ rows still fit when the Assistant is unpinned?"))
        try await capture("empty", modal, NotesModal(target: NotesModalTarget(chainSlug: "blank")))
        let rail = CGSize(width: 276, height: 260)
        try await capture("section", rail, WorkspaceNotesSection(project: nil).padding(.horizontal, 14)
            .font(.system(size: 11)).foregroundStyle(WorkspaceTheme.text).frame(maxHeight: .infinity, alignment: .top)
            .background(WorkspaceTheme.panel))

        try ChainNotes.setRemoved(true, note: ended, chainId: "work")
        app.noteRemoval = NoteRemoval(chainId: "work", note: ended, writer: app.noteWriter(ended), until: Date().addingTimeInterval(8))
        try await capture("removed-undo", modal, open(handed))
        app.noteRemoval = nil
        try FileManager.default.removeItem(at: #require(ChainNotes.file(chainId: "work")))
        try await capture("section-empty", rail, WorkspaceNotesSection(project: nil).padding(.horizontal, 14)
            .font(.system(size: 11)).foregroundStyle(WorkspaceTheme.text).frame(maxHeight: .infinity, alignment: .top)
            .background(WorkspaceTheme.panel))
    }
}
