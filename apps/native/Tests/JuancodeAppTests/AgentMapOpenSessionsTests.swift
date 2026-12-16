import AppKit
import JuancodeCore
import JuancodeWire
import Observation
import os
import SwiftUI
import Testing
@testable import JuancodeApp

@MainActor @Suite(.serialized) struct AgentMapOpenSessionsTests {
    private func meta(_ id: String, cwd: String = "/tmp/toolbar-project") -> SessionMeta {
        SessionMeta(id: id, provider: .codex, cwd: cwd, title: id,
                    status: .running, exitCode: nil, createdAt: 1, updatedAt: 1,
                    cliSessionId: nil, skipPermissions: false, worktreePath: nil, usage: nil)
    }

    @Test func countAndRowsFollowLiveMembershipAndMapScope() async throws {
        _ = NSApplication.shared
        let idle = meta("idle")
        let working = meta("working")
        let asking = meta("asking")
        let elsewhere = meta("elsewhere", cwd: "/tmp/other-project")
        var archived = meta("archived")
        archived.archived = true
        var historical = meta("historical")
        historical.status = .exited
        let detached = meta("detached")
        let rows = [idle, working, asking, elsewhere, archived, historical, detached]
        let core = FakeOracleCore(rows, liveIds: Set([idle, working, asking, elsewhere, archived].map(\.id)))
        let app = AppModel(core: core)
        let previousProject = app.agentMapProject
        defer { app.agentMapProject = previousProject }
        app.sessions = rows
        app.activities = [idle.id: .idle, working.id: .busy, asking.id: .waitingInput]
        app.agentMapProject = nil
        app.agentMapOrigin = nil
        app.mapStore.rebuild()

        let all = AgentMapOpenSessions(app)
        #expect(all.count == 4)
        #expect(app.mapStore.openSessionCount(project: app.agentMapProject, origin: app.agentMapOrigin) == all.count)
        #expect(Set(all.sessions.map(\.id)) == [idle.id, working.id, asking.id, elsewhere.id])
        #expect(all.sessions.first { $0.id == idle.id }?.status == app.sessionOnAgentMap(idle.id)?.status)
        #expect(all.sessions.first { $0.id == asking.id }?.status.state == .needsYou)
        #expect(all.sessions.first { $0.id == idle.id }?.status.state == .idle)

        app.agentMapProject = idle.cwd
        let scoped = AgentMapOpenSessions(app)
        #expect(scoped.count == 3)
        #expect(app.mapStore.openSessionCount(project: app.agentMapProject, origin: app.agentMapOrigin) == scoped.count)
        #expect(Set(scoped.sessions.map(\.id)) == [idle.id, working.id, asking.id])
        app.agentMapOrigin = .assistant("unrelated-assistant")
        #expect(AgentMapOpenSessions(app).count == 0)
        #expect(app.mapStore.openSessionCount(project: app.agentMapProject, origin: app.agentMapOrigin) == 0)
        app.agentMapOrigin = nil

        // The same projection changes after activity, exit and archive events; no timer is needed.
        let changed = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = AgentMapOpenSessions(app).sessions
        } onChange: {
            changed.withLock { $0 = true }
        }
        app.activities[idle.id] = .waitingInput
        app.mapStore.rebuild()
        #expect(changed.withLock { $0 })
        #expect(AgentMapOpenSessions(app).sessions.first { $0.id == idle.id }?.status.state == .needsYou)
        core.live.withLock { _ = $0.removeValue(forKey: working.id) }
        app.sessions.removeAll { $0.id == working.id }
        app.sessions[try #require(app.sessions.firstIndex { $0.id == asking.id })].archived = true
        app.mapStore.rebuild()
        #expect(AgentMapOpenSessions(app).sessions.map(\.id) == [idle.id])
        #expect(app.mapStore.openSessionCount(project: app.agentMapProject, origin: app.agentMapOrigin) == 1)

        app.showingAgentMap = true
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 1000, height: 680),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        app.workspaceWidth = 1000
        let host = NSHostingView(rootView: VStack(spacing: 0) {
            AgentMapToolbar()
            AgentMapView()
        }.environment(app).environment(\.colorScheme, .dark).background(AgentMapStyle.canvas))
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }
        await Nap.ms(150)
        app.agentMap(.terminal(idle.id))
        await Nap.ms(250)
        #expect(app.agentMapTerminalHost == idle.id)
        for width in [1400, 540] {
            app.workspaceWidth = CGFloat(width)
            window.setContentSize(CGSize(width: width, height: 680))
            await Nap.ms(100)
            host.layoutSubtreeIfNeeded()
            #expect(app.agentMapTerminalHost == idle.id)
            if let path = ProcessInfo.processInfo.environment["JUANCODE_MAP_SNAPSHOTS"] {
                try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
                let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: rep)
                try #require(rep.representation(using: .png, properties: [:]))
                    .write(to: URL(fileURLWithPath: path).appendingPathComponent("toolbar-\(width).png"))
            }
        }
        #expect(core.liveKillIds.withLock { $0 }.isEmpty)
    }

    @Test func activityFramesDoNotRerunBadgeBody() async {
        _ = NSApplication.shared
        let scopedA = meta("scoped-a", cwd: "/tmp/toolbar-scoped")
        let scopedB = meta("scoped-b", cwd: "/tmp/toolbar-scoped")
        let elsewhere = meta("elsewhere", cwd: "/tmp/toolbar-elsewhere")
        let rows = [scopedA, scopedB, elsewhere]
        let core = FakeOracleCore(rows, liveIds: Set(rows.map(\.id)))
        let app = AppModel(core: core)
        let previousProject = app.agentMapProject
        defer { app.agentMapProject = previousProject }
        app.sessions = rows
        app.activities = [scopedA.id: .idle, scopedB.id: .idle, elsewhere.id: .idle]
        app.agentMapProject = scopedA.cwd
        app.agentMapOrigin = nil
        app.mapStore.rebuild()

        AgentMapOpenSessionsBadge.bodyEvaluations = 0
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 1000, height: 60),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        app.workspaceWidth = 1000
        let host = NSHostingView(rootView: AgentMapToolbar().environment(app).environment(\.colorScheme, .dark))
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }
        await Nap.ms(100)
        host.layoutSubtreeIfNeeded()

        let baseline = AgentMapOpenSessionsBadge.bodyEvaluations
        #expect(baseline >= 1)
        #expect(app.mapStore.openSessionCount(project: app.agentMapProject, origin: app.agentMapOrigin)
                == AgentMapOpenSessions(app).count)
        #expect(AgentMapOpenSessions(app).count == 2)

        // Activity frames outside the map scope (and inside it) — including busy/waiting
        // transitions that mutate `runningTally` — must not re-run the badge body.
        var sawBusyChange = false
        for next: SessionActivity in [.busy, .waitingInput, .idle] {
            app.activities[elsewhere.id] = next
            app.refresh()
            if app.busySessionCount > 0 { sawBusyChange = true }
            app.mapStore.rebuild()
            await Nap.ms(30)
            host.layoutSubtreeIfNeeded()
        }
        #expect(sawBusyChange)
        #expect(AgentMapOpenSessionsBadge.bodyEvaluations == baseline)

        for next: SessionActivity in [.busy, .waitingInput, .idle] {
            app.activities[scopedA.id] = next
            app.refresh()
            app.mapStore.rebuild()
            await Nap.ms(30)
            host.layoutSubtreeIfNeeded()
        }
        #expect(AgentMapOpenSessionsBadge.bodyEvaluations == baseline)

        // Changing scope re-runs the badge body and matches the unfiltered popover list.
        app.agentMapProject = nil
        await Nap.ms(50)
        host.layoutSubtreeIfNeeded()
        #expect(AgentMapOpenSessionsBadge.bodyEvaluations > baseline)
        #expect(app.mapStore.openSessionCount(project: app.agentMapProject, origin: app.agentMapOrigin) == 3)
        #expect(AgentMapOpenSessions(app).count == 3)
    }
}
