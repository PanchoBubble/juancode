import AppKit
import SwiftUI
import Testing
import JuancodeCore
import JuancodeServices
import JuancodeWire
@testable import JuancodeApp

@Suite(.serialized) @MainActor struct WorkspaceAssistantTests {
    private func meta(_ id: String, cwd: String = "/project", parent: String? = nil, archived: Bool = false) -> SessionMeta {
        var value = SessionMeta(id: id, provider: .codex, cwd: cwd, title: id, status: .exited,
            exitCode: 0, createdAt: 100, updatedAt: 200, cliSessionId: "retained-\(id)",
            skipPermissions: false, worktreePath: nil, usage: nil, parentSessionId: parent)
        value.archived = archived
        return value
    }

    @Test func assignmentsUseExactProjectAndChatAncestryIncludingRetainedHistory() {
        let sessions = [meta("oracle"), meta("other"), meta("a", parent: "oracle"),
            meta("nested", parent: "a", archived: true), meta("elsewhere", cwd: "/project-suffix", parent: "oracle"),
            meta("different-chat", parent: "other"), meta("unrelated")]
        let scoped = WorkspaceAssistantState.work(chat: "oracle", sessions: sessions, chats: ["oracle", "other"], project: "/project")
        #expect(Set(scoped.map(\.id)) == ["a", "nested"])
        #expect(scoped.first { $0.id == "nested" }?.cliSessionId == "retained-nested")
        #expect(WorkspaceAssistantState.work(chat: nil, sessions: sessions, chats: ["oracle"], project: nil).isEmpty)
        #expect(WorkspaceAssistantState.work(chat: "oracle", sessions: sessions, chats: ["oracle", "other"], project: nil).count == 3)
    }

    @Test func earlierBriefsKeepConversationAndNotificationProjectBoundaries() throws {
        let date = try #require(AssistantModel.date("2026-12-15T12:00:00Z"))
        let yesterday = try #require(Calendar.current.date(byAdding: .day, value: -1, to: date))
        let messages = [
            AssistantMessage(id: "brief:today", conversationId: "daily", role: "assistant", text: "Today's brief", createdAt: "2026-12-15T12:00:00Z"),
            AssistantMessage(id: "brief:previous", conversationId: "daily", role: "assistant", text: "Earlier brief", createdAt: "2026-12-14T12:00:00Z"),
            AssistantMessage(id: "other", conversationId: "oracle", role: "assistant", text: "Other conversation", createdAt: "2026-12-14T12:00:00Z")]
        #expect(WorkspaceAssistantState.messages(messages, conversation: "daily", day: yesterday).map(\.id) == ["brief:previous"])
        #expect(WorkspaceAssistantState.messages(messages, conversation: "daily", day: date).map(\.id) == ["brief:today"])
        let sessions = [meta("a"), meta("b", cwd: "/project-suffix")]
        func entry(_ id: String, session: String?, day: Date) -> NotifyFeedEntry {
            NotifyFeedEntry(id: id, kind: "info", title: id, body: "", key: id, sessionId: session,
                at: day.timeIntervalSince1970 * 1000, resolved: false)
        }
        let feed = [entry("mine", session: "a", day: date), entry("other-project", session: "b", day: date),
            entry("unknown-project", session: nil, day: date), entry("yesterday", session: "a", day: yesterday)]
        #expect(WorkspaceAssistantState.notifications(feed, sessions: sessions, project: "/project", day: date).map(\.id) == ["mine"])
        #expect(WorkspaceAssistantState.notifications(feed, sessions: sessions, project: nil, day: date).count == 3)
    }

    @Test func notificationDecisionLinkUsesExactHandoffAndSource() {
        let first = ChainHandoff(id: "first", chainSlug: "chain", source: .session("a"), target: .human, summary: "First question")
        let second = ChainHandoff(id: "second", chainSlug: "chain", source: .session("a"), target: .human, summary: "Second question")
        func entry(key: String, session: String?) -> NotifyFeedEntry {
            NotifyFeedEntry(id: "notice", kind: "blocking", title: "Needs you", body: "", key: key,
                sessionId: session, at: 0, resolved: false)
        }
        #expect(WorkspaceAssistantState.decision(for: entry(key: "ask:second", session: "a"), questions: [first, second])?.id == "second")
        #expect(WorkspaceAssistantState.decision(for: entry(key: "ask:second", session: "b"), questions: [first, second]) == nil)
        #expect(WorkspaceAssistantState.decision(for: entry(key: "oracle:a:1", session: "a"), questions: [first, second]) == nil)
    }

    @Test func browsingSavedChatsPreservesSessionAndDoesNotResumeSpawnOrDelete() async {
        _ = NSApplication.shared
        let sessions = [meta("workspace-chat-a", cwd: OraclePaths.controlDir), meta("workspace-chat-b", cwd: OraclePaths.controlDir, archived: true), meta("not-an-oracle")]
        let core = FakeOracleCore(sessions)
        let model = AppModel(core: core)
        let oracle = OracleModel(app: model)
        await Nap.ms(30)
        let initialSelection = model.selection
        oracle.browseWorkspaceChat("workspace-chat-a")
        #expect(oracle.oracleSessionId == "workspace-chat-a")
        oracle.workspaceAssistant.drafts["workspace-chat-a"] = .init(text: "Unsent first draft", files: [URL(fileURLWithPath: "/tmp/first.png")])
        oracle.browseWorkspaceChat("workspace-chat-b")
        #expect(oracle.oracleSessionId == "workspace-chat-b")
        #expect(oracle.canResumeActiveOracle)
        #expect(oracle.oracleProvider == .codex)
        #expect(model.selection == initialSelection)
        oracle.browseWorkspaceChat("not-an-oracle")
        #expect(oracle.oracleSessionId == "workspace-chat-b")
        oracle.browseWorkspaceChat("workspace-chat-a")
        #expect(oracle.workspaceAssistant.drafts["workspace-chat-a"]?.text == "Unsent first draft")
        #expect(core.created.withLock { $0 }.isEmpty)
        #expect(core.killedIds.withLock { $0 }.isEmpty)
        #expect(core.deletedIds.withLock { $0 }.isEmpty)
        #expect(core.metas.withLock { $0 } == sessions)
    }

    @Test func mountedChatSwitchKeepsDraftsAndTranscriptIdentity() async throws {
        _ = NSApplication.shared
        let sessions = [meta("workspace-chat-a", cwd: OraclePaths.controlDir), meta("workspace-chat-b", cwd: OraclePaths.controlDir)]
        let core = FakeOracleCore(sessions)
        let model = AppModel(core: core)
        let oracle = OracleModel(app: model)
        await Nap.ms(30)
        oracle.oracleSessionId = "workspace-chat-a"
        oracle.workspaceAssistant.drafts["workspace-chat-a"] = .init(text: "First unsent draft", files: [URL(fileURLWithPath: "/tmp/first.png")])
        oracle.workspaceAssistant.drafts["workspace-chat-b"] = .init(text: "Second unsent draft")
        var requested: [String] = []
        func view(_ id: String) -> some View {
            AssistantChatView(sessionId: id, readTranscript: { key in
                requested.append(key)
                return [.init(seq: 1, role: "assistant", tool: nil, text: "Saved transcript for \(key)")]
            }).environment(model).environment(oracle)
        }
        let host = NSHostingView(rootView: view("workspace-chat-a"))
        let window = NSWindow(contentRect: CGRect(x: -10000, y: -10000, width: 650, height: 620), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }
        await Nap.ms(120)
        oracle.oracleSessionId = "workspace-chat-b"
        host.rootView = view("workspace-chat-b")
        await Nap.ms(120)
        #expect(oracle.workspaceAssistant.drafts["workspace-chat-a"]?.text == "First unsent draft")
        #expect(oracle.workspaceAssistant.drafts["workspace-chat-a"]?.files.count == 1)
        #expect(oracle.workspaceAssistant.drafts["workspace-chat-b"]?.text == "Second unsent draft")
        #expect(Set(requested) == ["workspace-chat-a", "workspace-chat-b"])
        #expect(core.created.withLock { $0 }.isEmpty)
        if let path = ProcessInfo.processInfo.environment["JUANCODE_ASSISTANT_SNAPSHOTS"] {
            try capture(host, path: path, name: "oracle-conversation")
        }
    }

    @Test func isolatedDestinationCaptures() async throws {
        guard let path = ProcessInfo.processInfo.environment["JUANCODE_ASSISTANT_SNAPSHOTS"] else { return }
        _ = NSApplication.shared
        let sessions = [meta("Restore sessions", cwd: OraclePaths.controlDir), meta("Release checklist", cwd: OraclePaths.controlDir),
            meta("Reconnect PTY", parent: "Restore sessions"), meta("Recover scrollback", parent: "Restore sessions", archived: true),
            meta("Mobile signing", cwd: "/mobile", parent: "Release checklist")]
        let core = FakeOracleCore(sessions, liveIds: ["Reconnect PTY"])
        let model = AppModel(core: core)
        let oracle = OracleModel(app: model)
        await Nap.ms(40)
        oracle.oracleSessionId = "Restore sessions"
        await oracle.assistant.selectFixture(true)
        let preferences = try #require(UserDefaults(suiteName: UUID().uuidString))
        preferences.set(false, forKey: "workspace.oracle.historyCollapsed")
        preferences.set(180.0, forKey: "workspace.oracle.historyWidth")
        func render<V: View>(_ view: V, width: CGFloat, name: String) async throws {
            let host = NSHostingView(rootView: view.environment(model).environment(oracle).defaultAppStorage(preferences))
            let window = NSWindow(contentRect: CGRect(x: -10000, y: -10000, width: width, height: 810), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderBack(nil)
            defer { window.close() }
            await Nap.ms(150)
            try capture(host, path: path, name: name)
        }
        try await render(WorkspaceOracleView(openSession: { _ in }, tab: .assigned), width: 1000, name: "oracle-assigned")
        model.agentMapProject = "/project"
        try await render(WorkspaceOracleView(openSession: { _ in }, tab: .past), width: 558, name: "oracle-past-scoped")
        try await render(WorkspaceAssistantDestination(), width: 1000, name: "assistant-brief")
        #expect(core.created.withLock { $0 }.isEmpty)
        #expect(core.deletedIds.withLock { $0 }.isEmpty)
    }

    private func capture(_ host: NSView, path: String, name: String) throws {
        host.layoutSubtreeIfNeeded()
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        try #require(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: path).appendingPathComponent(name + ".png"))
    }
}
