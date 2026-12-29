import AppKit
import Foundation
@testable import GhosttyTerminal
@testable import JuancodeClient
import JuancodeCore
import JuancodePersistence
import JuancodeServices
import JuancodeWire
import os
import SwiftUI
import Testing
@testable import JuancodeApp

@MainActor
@Suite(.serialized)
struct GhosttyLivePerformanceTests {
    private final class RecordingLiveSession: LiveSession, @unchecked Sendable {
        let meta: SessionMeta
        var id: String { meta.id }
        let isRunning = true
        let activity: SessionActivity = .idle
        let childPid: pid_t? = nil
        let resizes = OSAllocatedUnfairLock<[(cols: Int, rows: Int)]>(initialState: [])

        init(id: String = "live-perf-test") {
            meta = SessionMeta(id: id, provider: .claude, cwd: "/tmp", title: id,
                               status: .running, exitCode: nil, createdAt: 1, updatedAt: 1,
                               cliSessionId: nil, skipPermissions: false, worktreePath: nil, usage: nil)
        }

        func write(_ bytes: [UInt8]) {}
        func write(_ text: String) {}
        func submit(_ text: String, onResult: (@Sendable (PasteOutcome) -> Void)?) {}
        func insert(_ text: String, onResult: (@Sendable (PasteOutcome) -> Void)?) {}
        func autoSubmit(_ text: String, onResult: (@Sendable (AutoSubmitOutcome) -> Void)?) {}
        func kickQueue() {}
        func resizeLocal(cols: Int, rows: Int) -> Bool {
            resizes.withLock { $0.append((cols, rows)) }
            return true
        }
        func appliedGrid() -> (cols: Int, rows: Int)? { resizes.withLock { $0.last } }
        func releaseGrid(owner: String) {}
        func gridOwner() -> String? { nil }
        func onGridChange(_ listener: @escaping GridChangeListener) -> Cancel { {} }
        func getScrollback() -> [UInt8] { [] }
        func subscribeOutput(replay: Bool, _ listener: @escaping OutputListener) -> Cancel { {} }
        func subscribeFromModelSeed(_ onBytes: @escaping OutputListener) -> Cancel { {} }
        func repaintFromModel(matching grid: (cols: Int, rows: Int)?, _ onBytes: @escaping OutputListener) {}
        func kill() {}
        func markDormant() {}
        func markDormant(reason: SessionSleepReason, audit: [String: String]) {}
        func setTitle(_ title: String) {}
        func setArchived(_ archived: Bool) {}
        func onExit(_ listener: @escaping ExitListener) -> Cancel { {} }
        func onActivity(_ listener: @escaping ActivityListener) -> Cancel { {} }
        func onMetaChange(_ listener: @escaping MetaChangeListener) -> Cancel { {} }
    }

    private final class StubEphemeralBackend: EphemeralPtyBackend {
        var resizes: [(Int, Int)] = []
        func write(_ bytes: [UInt8]) {}
        func resize(cols: Int, rows: Int) -> Bool {
            resizes.append((cols, rows))
            return true
        }
        func kill() {}
    }

    private func installTestSurface(on tv: TerminalView) {
        var lastW: UInt32 = 800
        var lastH: UInt32 = 600
        tv.core.isAttached = { true }
        tv.core.scaleFactor = { 2.0 }
        tv.core.surface = TerminalSurface(testHooks: .init(
            setContentScale: { _, _ in },
            setSize: { w, h in
                lastW = w
                lastH = h
            },
            size: {
                TerminalGridMetrics(
                    columns: UInt16(max(1, lastW / 16)),
                    rows: UInt16(max(1, lastH / 32)),
                    widthPixels: lastW,
                    heightPixels: lastH,
                    cellWidthPixels: 16,
                    cellHeightPixels: 32
                )
            },
            refresh: {},
            draw: {}
        ))
    }

    private func findHost(in view: NSView) -> GhosttyHostView? {
        if let host = view as? GhosttyHostView { return host }
        return view.subviews.lazy.compactMap { findHost(in: $0) }.first
    }

    @Test
    func `GhosttyHostView skips unchanged applySize and syncs once per distinct resize`() {
        let tv = TerminalView(frame: NSRect(x: 0, y: 0, width: 500, height: 350))
        installTestSurface(on: tv)
        let host = GhosttyHostView(terminal: tv)

        // First apply establishes didApplySize.
        host.applySize(CGSize(width: 500, height: 350))
        let baselineSyncs = tv.metricsSyncCount
        let baselineDrawable = tv.metalDrawableUpdateCount
        #expect(baselineSyncs == 1)
        #expect(baselineDrawable == 1)

        // Repeated SwiftUI updates at identical bounds produce 0 C size syncs and 0 drawable writes.
        for _ in 0 ..< 10 {
            host.applySize(CGSize(width: 500, height: 350))
            host.layout()
            host.setFrameSize(NSSize(width: 500, height: 350))
        }
        #expect(tv.metricsSyncCount == baselineSyncs)
        #expect(tv.metalDrawableUpdateCount == baselineDrawable)

        // A single frame resize across applySize + setFrameSize + layout syncs metrics once.
        let resized = CGSize(width: 620, height: 410)
        host.applySize(resized)
        host.setFrameSize(resized)
        host.layout()
        tv.layout()
        #expect(tv.metricsSyncCount == baselineSyncs + 1)
        #expect(tv.metalDrawableUpdateCount == baselineDrawable + 1)

        // Forced apply (reveal / manual resync) runs 1 sync without rewriting unchanged drawableSize.
        host.applySize(resized, force: true)
        #expect(tv.metricsSyncCount == baselineSyncs + 2)
        #expect(tv.metalDrawableUpdateCount == baselineDrawable + 1)
    }

    @Test
    func `GhosttyEphemeral uses target bounds, freezes layout when hidden, and coalesces burst PTY output`() async throws {
        _ = NSApplication.shared
        let targetSize = CGSize(width: 540, height: 320)
        let window = NSWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: targetSize.width, height: targetSize.height),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }

        // Mounting GhosttyEphemeral via SwiftUI initializes TerminalView at target bounds, not 800x600.
        let mountedBackend = StubEphemeralBackend()
        let mountedPty = EphemeralPty(id: "ephemeral-mount-test", backend: mountedBackend)
        let hosting = NSHostingView(
            rootView: GhosttyEphemeral(pty: mountedPty, hidden: false, isEditor: false, onExit: {})
                .frame(width: targetSize.width, height: targetSize.height)
        )
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        await Nap.ms(30)
        let mountedHost = try #require(findHost(in: hosting))
        #expect(mountedHost.terminal.frame.size == targetSize)

        // Direct coordinator verification: hide freezes host layout; burst PTY chunks coalesce to 1 flush.
        let backend = StubEphemeralBackend()
        let pty = EphemeralPty(id: "ephemeral-test", backend: backend)
        let tv = TerminalView(frame: CGRect(origin: .zero, size: targetSize))
        let coordinator = GhosttyEphemeral.Coordinator(pty: pty, onExit: {})
        coordinator.attach(to: tv)
        installTestSurface(on: tv)
        let host = GhosttyHostView(terminal: tv)
        host.applySize(targetSize)

        let revealedOnHide = coordinator.setHidden(true, host: host)
        #expect(!revealedOnHide)
        #expect(host.layoutFrozen)
        #expect(host.isHidden)

        let syncsWhileHidden = tv.metricsSyncCount
        #expect(syncsWhileHidden == 1)
        let hiddenTarget = CGSize(width: 420, height: 240)
        host.setFrameSize(hiddenTarget)
        host.layout()
        host.applySize(hiddenTarget)
        #expect(tv.metricsSyncCount == syncsWhileHidden)
        #expect(tv.frame.size == targetSize)

        let revealedOnShow = coordinator.setHidden(false, host: host)
        #expect(revealedOnShow)
        #expect(!host.layoutFrozen)
        #expect(!host.isHidden)
        host.applySize(hiddenTarget, force: true)
        #expect(tv.frame.size == hiddenTarget)
        #expect(tv.metricsSyncCount == syncsWhileHidden + 1)

        await Nap.ms(20)
        let flushesBefore = coordinator.coalescedFlushCount
        for i in 0 ..< 30 {
            pty.receive(Array("chunk-\(i)\r\n".utf8))
        }
        await Nap.ms(30)
        #expect(coordinator.coalescedFlushCount == flushesBefore + 1)

        coordinator.detach()
    }

    @Test
    func `GhosttyHostView freezes layout and sends one settled wire resize across LayoutTransitionGate`() async throws {
        // Wait out any prior gate from another test before establishing baseline.
        while LayoutTransitionGate.shared.active { await Nap.ms(20) }

        let session = RecordingLiveSession()
        let initial = CGSize(width: 500, height: 350)
        let tv = TerminalView(frame: CGRect(origin: .zero, size: initial))
        let coordinator = GhosttyLive.Coordinator(session: session, remembersSize: false)
        coordinator.attach(to: tv)
        installTestSurface(on: tv)
        let host = GhosttyHostView(terminal: tv)
        defer {
            host.cancelGateSettle()
            coordinator.detach()
        }

        // Initial apply sets baseline frame, drawable, and grid.
        host.applySize(initial)
        let baselineSyncs = tv.metricsSyncCount
        let baselineDrawable = tv.metalDrawableUpdateCount
        let baselineResizes = session.resizes.withLock { $0.count }
        #expect(baselineSyncs == 1)
        #expect(baselineDrawable == 1)
        #expect(baselineResizes == 1)

        // Simulate a 15-frame left-sidebar slide while LayoutTransitionGate is active.
        LayoutTransitionGate.shared.begin(for: .milliseconds(120))
        for step in 1 ... 15 {
            let stepSize = CGSize(width: 500 + CGFloat(step * 20), height: 350)
            host.setFrameSize(stepSize)
            host.layout()
            host.applySize(stepSize)
        }
        // Zero intermediate drawable resizes, metric syncs, or SIGWINCH wire frames during slide.
        #expect(tv.frame.size == initial)
        #expect(tv.metricsSyncCount == baselineSyncs)
        #expect(tv.metalDrawableUpdateCount == baselineDrawable)
        #expect(session.resizes.withLock { $0.count } == baselineResizes)

        // After the gate expires, Ghostty settles once at the final 800x350 width.
        await Nap.ms(220)
        let settled = CGSize(width: 800, height: 350)
        #expect(tv.frame.size == settled)
        #expect(tv.metricsSyncCount == baselineSyncs + 1)
        #expect(tv.metalDrawableUpdateCount == baselineDrawable + 1)
        let sent = session.resizes.withLock { $0 }
        #expect(sent.count == baselineResizes + 1)
        #expect(sent.last?.cols == 100)
        #expect(sent.last?.rows == 21)

        // Net-zero toggle (shrink then return to 800x350 before gate expires) produces 0 resizes.
        let beforeNetZeroSyncs = tv.metricsSyncCount
        let beforeNetZeroDrawable = tv.metalDrawableUpdateCount
        let beforeNetZeroResizes = sent.count
        LayoutTransitionGate.shared.begin(for: .milliseconds(100))
        host.applySize(CGSize(width: 620, height: 350))
        host.applySize(settled)
        await Nap.ms(180)
        #expect(tv.metricsSyncCount == beforeNetZeroSyncs)
        #expect(tv.metalDrawableUpdateCount == beforeNetZeroDrawable)
        #expect(session.resizes.withLock { $0.count } == beforeNetZeroResizes)

        // Ephemeral PTY panes share the same freeze + single settle behavior.
        let backend = StubEphemeralBackend()
        let pty = EphemeralPty(id: "ephemeral-gate-test", backend: backend)
        let etv = TerminalView(frame: CGRect(origin: .zero, size: initial))
        let eco = GhosttyEphemeral.Coordinator(pty: pty, onExit: {})
        eco.attach(to: etv)
        installTestSurface(on: etv)
        let ehost = GhosttyHostView(terminal: etv)
        defer {
            ehost.cancelGateSettle()
            eco.detach()
        }
        ehost.applySize(initial)
        let eBaselineResizes = backend.resizes.count
        LayoutTransitionGate.shared.begin(for: .milliseconds(100))
        for step in 1 ... 10 {
            ehost.applySize(CGSize(width: 500 + CGFloat(step * 20), height: 350))
        }
        #expect(backend.resizes.count == eBaselineResizes)
        await Nap.ms(180)
        #expect(backend.resizes.count == eBaselineResizes + 1)
        #expect(etv.frame.size == CGSize(width: 700, height: 350))
    }

    @Test
    func `LayoutWidthPublisher defers intermediate transition frames and ChainQuestionsWindow arms gate`() async throws {
        while LayoutTransitionGate.shared.active { await Nap.ms(20) }

        let publisher = LayoutWidthPublisher()
        var current: CGFloat = 0
        var published: [CGFloat] = []

        // Initial width publishes immediately even if a gate is active.
        LayoutTransitionGate.shared.begin(for: .milliseconds(100))
        publisher.update(900, current: current) { width in
            current = width
            published.append(width)
        }
        #expect(published == [900])

        // 20 intermediate animation frames during the gate produce 0 writes.
        for step in 1 ... 20 {
            publisher.update(900 + CGFloat(step * 14), current: current) { width in
                current = width
                published.append(width)
            }
        }
        #expect(published == [900])

        // Once the gate expires, exactly one settled width is published.
        await Nap.ms(180)
        #expect(published == [900, 1180])

        // ChainQuestionsWindow dock/close arms LayoutTransitionGate when isDocked changes.
        _ = NSApplication.shared
        let core = FakeOracleCore([], liveIds: [])
        let app = AppModel(core: core)
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 900, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        app.hostWindow = window

        let previousPoppedOut = UserDefaults.standard.object(forKey: "questions.poppedOut")
        UserDefaults.standard.set(false, forKey: "questions.poppedOut")
        defer {
            if let previousPoppedOut { UserDefaults.standard.set(previousPoppedOut, forKey: "questions.poppedOut") }
            else { UserDefaults.standard.removeObject(forKey: "questions.poppedOut") }
        }

        while LayoutTransitionGate.shared.active { await Nap.ms(20) }
        app.questionsWindow.show(.toolbar, model: app)
        #expect(app.questionsWindow.isDocked)
        #expect(LayoutTransitionGate.shared.active)

        while LayoutTransitionGate.shared.active { await Nap.ms(20) }
        app.questionsWindow.close()
        #expect(!app.questionsWindow.isDocked)
        #expect(LayoutTransitionGate.shared.active)
    }

    private final class StubRemoteTransport: RemoteSessionTransport, @unchecked Sendable {
        let backendName = "rust"
        let resizes = OSAllocatedUnfairLock<[(cols: Int, rows: Int, take: Bool)]>(initialState: [])
        func supports(_ capability: CoreCapability) -> Bool { true }
        func sendInput(sessionId: String, text: String) {}
        func sendResize(sessionId: String, cols: Int, rows: Int, take: Bool) -> Int {
            resizes.withLock {
                $0.append((cols, rows, take))
                return $0.count
            }
        }
        func sendAttach(sessionId: String, cols: Int, rows: Int) {}
        func sendKill(sessionId: String) {}
        func sendSleep(sessionId: String) -> Bool { true }
        @discardableResult
        func sendSetMeta(sessionId: String, title: String?, archived: Bool?) -> Bool { true }
        func persist(_ meta: SessionMeta, scrollback: [UInt8]?) {}
    }

    @Test
    func `GhosttyLive pooled reveal skips resize and seedBytes when idle, feeds delta on small output, and re-seeds on grid change`() async throws {
        while LayoutTransitionGate.shared.active { await Nap.ms(20) }

        let transport = StubRemoteTransport()
        let meta = SessionMeta(id: "pool-reveal-test", provider: .claude, cwd: "/tmp", title: "Pool Test",
                               status: .running, exitCode: nil, createdAt: 1, updatedAt: 1,
                               cliSessionId: nil, skipPermissions: false, worktreePath: nil, usage: nil)
        let session = RemoteLiveSession(meta: meta, running: true, transport: transport, clientId: "mac-1")

        let initialSize = CGSize(width: 480, height: 320) // 60 cols x 20 rows at 2x / 16x32px
        let tv = TerminalView(frame: CGRect(origin: .zero, size: initialSize))
        let coordinator = GhosttyLive.Coordinator(session: session, remembersSize: false)
        var fedBatches: [String] = []
        coordinator.onFeed = { bytes in
            fedBatches.append(String(decoding: bytes, as: UTF8.self))
        }
        coordinator.attach(to: tv)
        installTestSurface(on: tv)
        let host = GhosttyHostView(terminal: tv)
        defer {
            host.cancelGateSettle()
            coordinator.detach()
        }

        // Initial mount + surface attach + core acking the 60x20 grid.
        host.applySize(initialSize)
        session.apply(resizeAck: 60, rows: 20, applied: true, denied: false, owner: "mac-1")
        session.apply(output: Array("scrollback-line-1\r\nscrollback-line-2\r\n".utf8))
        coordinator.terminalDidAttachSurface(try #require(tv.core.surface))
        await Nap.ms(30)
        #expect(coordinator.lastResumeMode == .reseeded)
        #expect(!fedBatches.isEmpty)

        // 1) Idle hide -> reveal at same grid: 0 resizes, 0 seedBytes / 0 bytes fed, 0 delayed repaints.
        let resizesBeforeIdle = transport.resizes.withLock { $0.count }
        fedBatches.removeAll()

        #expect(!coordinator.setHidden(true, host: host))
        // Occluded surface must refuse Metal redraw ticks.
        let ticksWhileOccluded = tv.renderTickCount
        tv.requestRedraw()
        #expect(tv.renderTickCount == ticksWhileOccluded)

        #expect(coordinator.setHidden(false, host: host))
        host.applySize(initialSize, force: true)
        coordinator.completeReveal()
        #expect(coordinator.lastResumeMode == .unchanged)
        #expect(transport.resizes.withLock { $0.count } == resizesBeforeIdle)

        // Wait past the old 250ms + 140ms delayed repaint window: still 0 bytes fed and 0 resizes.
        await Nap.ms(450)
        #expect(fedBatches.isEmpty)
        #expect(transport.resizes.withLock { $0.count } == resizesBeforeIdle)

        // 2) Hide -> small delta at same grid -> reveal: feeds only delta without ESC c ESC[3J wipe, 0 resizes.
        // Also cover a chunk queued in the coalescer right before hide (before drain) so zero bytes are lost.
        session.apply(output: Array("pre-hide-queued\r\n".utf8))
        #expect(!coordinator.setHidden(true, host: host))
        session.apply(output: Array("small-delta-1\r\n".utf8))
        session.apply(output: Array("small-delta-2\r\n".utf8))
        #expect(coordinator.setHidden(false, host: host))
        host.applySize(initialSize, force: true)
        coordinator.completeReveal()
        await Nap.ms(30)
        #expect(coordinator.lastResumeMode == .delta(byteCount: 47))
        #expect(transport.resizes.withLock { $0.count } == resizesBeforeIdle)
        #expect(fedBatches == ["pre-hide-queued\r\nsmall-delta-1\r\nsmall-delta-2\r\n"])
        #expect(!fedBatches.joined().contains("\u{1b}c\u{1b}[3J"))

        // 3) Hide -> panel width changes while hidden -> reveal: sends 1 resize and cleanly re-seeds.
        fedBatches.removeAll()
        let resizesBeforeChange = transport.resizes.withLock { $0.count }
        #expect(!coordinator.setHidden(true, host: host))
        let widerSize = CGSize(width: 640, height: 320) // 80 cols x 20 rows
        #expect(coordinator.setHidden(false, host: host))
        host.applySize(widerSize, force: true)
        coordinator.completeReveal()
        await Nap.ms(30)
        #expect(coordinator.lastResumeMode == .reseeded)
        #expect(transport.resizes.withLock { $0.count } == resizesBeforeChange + 1)
        #expect(transport.resizes.withLock { $0.last?.cols } == 80)
        #expect(fedBatches.joined().contains("\u{1b}c\u{1b}[3J"))
    }

    @Test
    func `SessionContainer occludes pooled Ghostty surfaces when chromeShown is false while preserving popout ownership`() async throws {
        _ = NSApplication.shared
        let prevGhostty = TerminalBackend.shared.useGhostty
        TerminalBackend.shared.setUseGhostty(true)
        defer { TerminalBackend.shared.setUseGhostty(prevGhostty) }

        let meta = SessionMeta(id: "s-occlude", provider: .claude, cwd: "/tmp", title: "Occlude Test",
                               status: .running, exitCode: nil, createdAt: 1, updatedAt: 1,
                               cliSessionId: nil, skipPermissions: false, worktreePath: nil, usage: nil)
        let core = FakeOracleCore([meta], liveIds: [meta.id])
        let app = AppModel(core: core)
        let oracle = OracleModel(app: app)
        app.selection = meta.id
        app.noteLivePaneVisible(meta.id)

        let window = NSWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: 640, height: 420),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let hosting = NSHostingView(
            rootView: SessionContainer(meta: meta, chromeShown: true)
                .environment(app)
                .environment(oracle)
                .frame(width: 640, height: 420)
        )
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        await Nap.ms(50)

        let host = try #require(findHost(in: hosting))
        installTestSurface(on: host.terminal)
        #expect(!host.isHidden)
        #expect(!host.layoutFrozen)

        // Covering SessionContainer (map, PRs, Tickets, DiffReview, Designs) sets chromeShown=false -> occludes surface.
        hosting.rootView = SessionContainer(meta: meta, chromeShown: false)
            .environment(app)
            .environment(oracle)
            .frame(width: 640, height: 420)
        hosting.layoutSubtreeIfNeeded()
        await Nap.ms(30)
        #expect(host.isHidden)
        #expect(host.layoutFrozen)
        let occludedTicks = host.terminal.renderTickCount
        host.terminal.requestRedraw()
        #expect(host.terminal.renderTickCount == occludedTicks)

        // Ownership preserved: while mapPanelHost owns the session, even chromeShown=true keeps pooled host hidden.
        app.agentMapTerminalHost = meta.id
        hosting.rootView = SessionContainer(meta: meta, chromeShown: true)
            .environment(app)
            .environment(oracle)
            .frame(width: 640, height: 420)
        hosting.layoutSubtreeIfNeeded()
        await Nap.ms(30)
        #expect(host.isHidden)

        // Returning ownership to pool reveals the pooled host.
        app.agentMapTerminalHost = nil
        hosting.layoutSubtreeIfNeeded()
        await Nap.ms(30)
        #expect(!host.isHidden)
        #expect(!host.layoutFrozen)
    }

    private final class AutoAckTransport: RemoteSessionTransport, @unchecked Sendable {
        let backendName = "rust"
        let resizes = OSAllocatedUnfairLock<[(cols: Int, rows: Int, take: Bool)]>(initialState: [])
        let inputs = OSAllocatedUnfairLock<[String]>(initialState: [])
        weak var session: RemoteLiveSession?
        func supports(_ capability: CoreCapability) -> Bool { true }
        func sendInput(sessionId: String, text: String) {
            inputs.withLock { $0.append(text) }
        }
        func sendResize(sessionId: String, cols: Int, rows: Int, take: Bool) -> Int {
            let count = resizes.withLock {
                $0.append((cols, rows, take))
                return $0.count
            }
            session?.apply(resizeAck: cols, rows: rows, applied: true, denied: false, owner: "mac-1")
            return count
        }
        func sendAttach(sessionId: String, cols: Int, rows: Int) {}
        func sendKill(sessionId: String) {}
        func sendSleep(sessionId: String) -> Bool { true }
        @discardableResult
        func sendSetMeta(sessionId: String, title: String?, archived: Bool?) -> Bool { true }
        func persist(_ meta: SessionMeta, scrollback: [UInt8]?) {}
    }

    private final class SingleRemoteCore: CoreClient, @unchecked Sendable {
        let info = CoreServerInfo(protocolVersion: WireProtocol.version, capabilities: ["reopenResult"])
        let globalPause = GlobalPauseBook(storage: .memory())
        let sessionsList: OSAllocatedUnfairLock<[SessionMeta]>
        let liveMap: OSAllocatedUnfairLock<[String: RemoteLiveSession]>
        init(sessions: [RemoteLiveSession]) {
            self.sessionsList = OSAllocatedUnfairLock(initialState: sessions.map(\.meta))
            self.liveMap = OSAllocatedUnfairLock(initialState: Dictionary(uniqueKeysWithValues: sessions.map { ($0.id, $0) }))
        }
        private struct Refused: Error {}
        func create(provider: ProviderId, cwd: String, cols: Int, rows: Int, opts: SpawnOptions,
                    worktree: SessionWorktree?, dispatchId: String?, initialInput: String?,
                    fromSessionId: String?, role: String?,
                    onSeedFailure: (@Sendable (String, String) -> Void)?) throws -> any LiveSession { throw Refused() }
        func createEditorSession(parent: SessionMeta, file: String?, line: Int?, cols: Int, rows: Int) throws -> any LiveSession { throw Refused() }
        func resume(_ meta: SessionMeta, cols: Int, rows: Int, priorScrollback: [UInt8]) throws -> any LiveSession { throw Refused() }
        func reopenResult(_ id: String, cols: Int, rows: Int) throws -> any LiveSession { throw Refused() }
        func restartFresh(_ meta: SessionMeta, cols: Int, rows: Int) throws -> any LiveSession { throw Refused() }
        func setSkipPermissions(_ sessionId: String, skipPermissions: Bool, cols: Int, rows: Int) async throws -> any LiveSession { throw Refused() }
        func kill(_ sessionId: String) { _ = liveMap.withLock { $0.removeValue(forKey: sessionId) } }
        func liveSession(_ id: String) -> (any LiveSession)? { liveMap.withLock { $0[id] } }
        func liveSessions() -> [any LiveSession] { liveMap.withLock { Array($0.values) } }
        func onSessionCreated(_ listener: @escaping (any LiveSession) -> Void) -> () -> Void { {} }
        func sessions() -> [SessionMeta] { sessionsList.withLock { $0 } }
        func recentSessions(perProject: Int, olderProjects: Set<String>, alsoIds: Set<String>) -> SessionLoad {
            SessionLoad(sessions: sessions(), olderCounts: [:])
        }
        func session(_ id: String) -> SessionMeta? { sessionsList.withLock { $0.first { $0.id == id } } }
        func insertSession(_ meta: SessionMeta) { sessionsList.withLock { $0.append(meta) } }
        func updateSession(_ meta: SessionMeta, scrollback: [UInt8]) {}
        func deleteSession(_ id: String) { sessionsList.withLock { $0.removeAll { $0.id == id } } }
        func storedScrollback(_ id: String) -> [UInt8]? { nil }
        func setTitle(_ id: String, title: String) {}
        func setArchived(_ id: String, archived: Bool) {}
        func setCliSessionId(_ id: String, cliSessionId: String) {}
        func usedCliSessionIds() -> Set<String> { [] }
        func searchSessions(_ query: String, limit: Int) -> [SearchHit] { [] }
        func worktrees(cwd: String) async throws -> [Worktree] { [] }
        func enforceSessionCap(projectKey: (String) -> String, keepIds: Set<String>) {}
        func performMaintenance() throws -> GRDBStore.MaintenanceReport { throw Refused() }
        func queueMessage(_ sessionId: String, text: String) -> QueuedMessage { QueuedMessage(text: text) }
        func queuedMessages(_ sessionId: String) -> [QueuedMessage] { [] }
        func dequeueMessage(_ sessionId: String, messageId: String) -> Bool { false }
        func subscribeQueue(_ sessionId: String, _ listener: @escaping MessageQueue.Listener) -> @Sendable () -> Void { {} }
        func openEditorPty(cwd: String, file: String, line: Int?, cols: Int, rows: Int) throws -> EphemeralPty { throw Refused() }
        func openTerminalPty(cwd: String, cols: Int, rows: Int) throws -> EphemeralPty { throw Refused() }
        func trackedPrs() async -> [TrackedPr] { [] }
        func trackPr(_ pr: PullRequest, cwd: String, cols: Int, rows: Int, adoptSessionId: String?) async -> TrackedPr? { nil }
        func untrackPr(_ trackedId: String) async {}
        func resolveTrackNotification(trackedId: String, notificationId: String) async {}
        func subscribeTrackedPrs(_ onEvent: @escaping @Sendable (TrackedPrEvent) -> Void) async -> @Sendable () -> Void { {} }
        var crashOrphanIds: Set<String> { [] }
        var midTurnOrphanIds: Set<String> { [] }
        func markDesktopActive() {}
        func logSessionEvent(_ event: String, sessionId: String, project: String, fields: [String: String]) {}
        func flushSessionLog() -> String { "" }
        func setReaperIdleWindow(minutes: Int) async {}
        func setReaperProtectedIds(_ ids: Set<String>) async {}
        func shutdown() {}
        func shutdownGracefully(timeout: TimeInterval) {}
    }

    private func findAllHosts(in view: NSView) -> [GhosttyHostView] {
        var result: [GhosttyHostView] = []
        if let host = view as? GhosttyHostView { result.append(host) }
        for sub in view.subviews { result.append(contentsOf: findAllHosts(in: sub)) }
        return result
    }

    private func ioSurfaceSummary() -> (regions: Int, line: String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/vmmap")
        proc.arguments = ["-summary", "\(ProcessInfo.processInfo.processIdentifier)"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = Pipe()
        do {
            try proc.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            let out = String(decoding: data, as: UTF8.self)
            for raw in out.split(separator: "\n") {
                let line = String(raw)
                if line.hasPrefix("IOSurface") {
                    let cols = line.split(whereSeparator: \.isWhitespace)
                    let regions = cols.last.flatMap { Int($0) } ?? -1
                    return (regions, line)
                }
            }
            return (0, "IOSurface: none")
        } catch {
            return (-1, "vmmap error: \(error)")
        }
    }

    @MainActor
    private struct MapPanelHostFixture: View {
        let meta: SessionMeta
        let session: any LiveSession
        let mapOpen: Bool
        let showingMap: Bool
        var body: some View {
            ZStack {
                SessionContainer(meta: meta, chromeShown: !showingMap)
                    .frame(width: 640, height: 420)
                if showingMap && mapOpen {
                    MapLiveTerminal(session: session, sessionId: meta.id, focusToken: 0, autoFocusOnAppear: true)
                        .id(ObjectIdentifier(session))
                        .frame(width: 640, height: 420)
                }
            }
            .frame(width: 640, height: 420)
        }
    }

    @Test
    func `Map session panel reparents pooled Ghostty surface with zero resize, faster reopen, and working focus and input`() async throws {
        _ = NSApplication.shared
        let prevGhostty = TerminalBackend.shared.useGhostty
        TerminalBackend.shared.setUseGhostty(true)
        defer { TerminalBackend.shared.setUseGhostty(prevGhostty) }

        let transport = AutoAckTransport()
        let meta = SessionMeta(id: "s-map-reuse", provider: .claude, cwd: "/tmp", title: "Map Reuse",
                               status: .running, exitCode: nil, createdAt: 1, updatedAt: 1,
                               cliSessionId: nil, skipPermissions: false, worktreePath: nil, usage: nil)
        let session = RemoteLiveSession(meta: meta, running: true, transport: transport, clientId: "mac-1")
        transport.session = session
        let seedText = (0..<200).map { "line-\($0): The quick brown fox jumps over the lazy dog.\r\n" }.joined()
        session.apply(output: Array(seedText.utf8))

        let core = SingleRemoteCore(sessions: [session])
        let app = AppModel(core: core)
        let oracle = OracleModel(app: app)
        app.selection = meta.id
        app.noteLivePaneVisible(meta.id)

        let pool = GhosttySurfacePool.forModel(app)
        let key = GhosttySurfacePool.key(for: session, sessionId: meta.id, in: app)

        let window = NSWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: 640, height: 420),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.orderBack(nil)
        defer { window.close() }

        let hosting = NSHostingView(
            rootView: MapPanelHostFixture(meta: meta, session: session, mapOpen: false, showingMap: false)
                .environment(app)
                .environment(oracle)
        )
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        await Nap.ms(40)

        // 1) Workspace mounts one pooled surface; install test surface so attach/seed/resize hooks execute.
        let workspaceHost = try #require(findHost(in: hosting))
        let entry = try #require(pool.entry(for: key))
        #expect(entry.host === workspaceHost)
        #expect(pool.liveSurfaceCount == 1)
        #expect(pool.createCount == 1)
        installTestSurface(on: workspaceHost.terminal)
        workspaceHost.applySize(CGSize(width: 640, height: 420), force: true)
        entry.coordinator.terminalDidAttachSurface(try #require(workspaceHost.terminal.core.surface))
        await Nap.ms(30)
        #expect(entry.coordinator.lastResumeMode == .reseeded)

        // Switch to map (map panel closed): pooled surface occludes cleanly.
        app.showingAgentMap = true
        hosting.rootView = MapPanelHostFixture(meta: meta, session: session, mapOpen: false, showingMap: true)
            .environment(app)
            .environment(oracle)
        hosting.layoutSubtreeIfNeeded()
        await Nap.ms(30)
        #expect(workspaceHost.isHidden)
        #expect(workspaceHost.layoutFrozen)
        let iosClosed = ioSurfaceSummary()

        // 2) Open map session panel: reparents the EXACT same host with 0 extra surfaces or IOSurface regions.
        app.agentMapTerminalHost = meta.id
        hosting.rootView = MapPanelHostFixture(meta: meta, session: session, mapOpen: true, showingMap: true)
            .environment(app)
            .environment(oracle)
        hosting.layoutSubtreeIfNeeded()
        await Nap.ms(40)

        let hostsWhileMapOpen = findAllHosts(in: hosting)
        #expect(hostsWhileMapOpen.count == 1)
        #expect(hostsWhileMapOpen.first === workspaceHost)
        #expect(!workspaceHost.isHidden)
        #expect(!workspaceHost.layoutFrozen)
        #expect(pool.liveSurfaceCount == 1)
        #expect(pool.createCount == 1)
        #expect(pool.reuseCount >= 1)
        #expect(entry.coordinator.remembersSize == false)
        let iosOpen = ioSurfaceSummary()
        #expect(iosOpen.regions <= iosClosed.regions)

        // Typing & focus work in the map panel.
        #expect(window.makeFirstResponder(workspaceHost.terminal))
        #expect(window.firstResponder === workspaceHost.terminal)
        workspaceHost.onDrop?("typed-in-map")
        #expect(transport.inputs.withLock { $0.last } == "typed-in-map")

        // 3a) Close and reopen map panel while idle at the same grid: 0 resizes, .unchanged, 0 bytes fed.
        app.agentMapTerminalHost = nil
        hosting.rootView = MapPanelHostFixture(meta: meta, session: session, mapOpen: false, showingMap: true)
            .environment(app)
            .environment(oracle)
        hosting.layoutSubtreeIfNeeded()
        await Nap.ms(30)
        #expect(workspaceHost.isHidden)
        #expect(pool.liveSurfaceCount == 1)

        var fedDuringIdleReopen: [String] = []
        entry.coordinator.onFeed = { fedDuringIdleReopen.append(String(decoding: $0, as: UTF8.self)) }
        let resizesBeforeIdleReopen = transport.resizes.withLock { $0.count }
        app.agentMapTerminalHost = meta.id
        hosting.rootView = MapPanelHostFixture(meta: meta, session: session, mapOpen: true, showingMap: true)
            .environment(app)
            .environment(oracle)
        hosting.layoutSubtreeIfNeeded()
        await Nap.ms(40)

        #expect(findAllHosts(in: hosting).count == 1)
        #expect(findAllHosts(in: hosting).first === workspaceHost)
        #expect(transport.resizes.withLock { $0.count } == resizesBeforeIdleReopen)
        #expect(entry.coordinator.lastResumeMode == .unchanged)
        #expect(fedDuringIdleReopen.isEmpty)

        // 3b) Close map panel, stream a small output delta, then reopen: delta-resumes without resize or scrollback wipe.
        app.agentMapTerminalHost = nil
        hosting.rootView = MapPanelHostFixture(meta: meta, session: session, mapOpen: false, showingMap: true)
            .environment(app)
            .environment(oracle)
        hosting.layoutSubtreeIfNeeded()
        await Nap.ms(30)
        #expect(workspaceHost.isHidden)
        #expect(pool.liveSurfaceCount == 1)

        var fedDuringDeltaReopen: [String] = []
        entry.coordinator.onFeed = { fedDuringDeltaReopen.append(String(decoding: $0, as: UTF8.self)) }
        session.apply(output: Array("delta-while-closed\r\n".utf8))
        let resizesBeforeReopen = transport.resizes.withLock { $0.count }
        app.agentMapTerminalHost = meta.id
        hosting.rootView = MapPanelHostFixture(meta: meta, session: session, mapOpen: true, showingMap: true)
            .environment(app)
            .environment(oracle)
        hosting.layoutSubtreeIfNeeded()
        await Nap.ms(40)

        #expect(findAllHosts(in: hosting).count == 1)
        #expect(findAllHosts(in: hosting).first === workspaceHost)
        #expect(transport.resizes.withLock { $0.count } == resizesBeforeReopen)
        #expect(entry.coordinator.lastResumeMode == .delta(byteCount: 20))
        #expect(fedDuringDeltaReopen.joined() == "delta-while-closed\r\n")
        #expect(!fedDuringDeltaReopen.joined().contains("\u{1b}c\u{1b}[3J"))

        // 4) Return to workspace: reparents the EXACT same host back, restores remembersSize=true, focus & input work.
        app.agentMapTerminalHost = nil
        app.showingAgentMap = false
        hosting.rootView = MapPanelHostFixture(meta: meta, session: session, mapOpen: false, showingMap: false)
            .environment(app)
            .environment(oracle)
        hosting.layoutSubtreeIfNeeded()
        await Nap.ms(40)

        #expect(findAllHosts(in: hosting).count == 1)
        #expect(findAllHosts(in: hosting).first === workspaceHost)
        #expect(!workspaceHost.isHidden)
        #expect(!workspaceHost.layoutFrozen)
        #expect(entry.coordinator.remembersSize == true)
        #expect(window.makeFirstResponder(workspaceHost.terminal))
        #expect(window.firstResponder === workspaceHost.terminal)
        workspaceHost.onDrop?("typed-in-workspace")
        #expect(transport.inputs.withLock { $0.last } == "typed-in-workspace")

        // 5) Explicit Refresh Terminal replaces the single pooled surface cleanly (still 1 live surface).
        app.showingAgentMap = true
        app.agentMapTerminalHost = meta.id
        hosting.rootView = MapPanelHostFixture(meta: meta, session: session, mapOpen: true, showingMap: true)
            .environment(app)
            .environment(oracle)
        hosting.layoutSubtreeIfNeeded()
        await Nap.ms(30)

        app.mapStore.refreshTerminal(meta.id)
        hosting.rootView = MapPanelHostFixture(meta: meta, session: session, mapOpen: true, showingMap: true)
            .environment(app)
            .environment(oracle)
        hosting.layoutSubtreeIfNeeded()
        await Nap.ms(40)

        let refreshedHost = try #require(findHost(in: hosting))
        #expect(refreshedHost !== workspaceHost)
        #expect(pool.liveSurfaceCount == 1)
        #expect(pool.createCount == 2)
    }

    @Test
    func `Pooled map panel reopen is over 50 percent faster than rebuilding a fresh surface and emits zero PTY resizes`() async throws {
        _ = NSApplication.shared
        while LayoutTransitionGate.shared.active { await Nap.ms(20) }

        let transport = AutoAckTransport()
        let meta = SessionMeta(id: "s-ab-bench", provider: .claude, cwd: "/tmp", title: "AB Bench",
                               status: .running, exitCode: nil, createdAt: 1, updatedAt: 1,
                               cliSessionId: nil, skipPermissions: false, worktreePath: nil, usage: nil)
        let session = RemoteLiveSession(meta: meta, running: true, transport: transport, clientId: "mac-1")
        transport.session = session
        let seedText = (0..<400).map { "row-\($0): 0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ\r\n" }.joined()
        session.apply(output: Array(seedText.utf8))

        let size = CGSize(width: 640, height: 420)
        let window = NSWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: size.width, height: size.height),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let root = NSView(frame: NSRect(origin: .zero, size: size))
        window.contentView = root
        defer { window.close() }

        func flushMainQueue() async {
            await withCheckedContinuation { cont in
                DispatchQueue.main.async { cont.resume() }
            }
        }

        // Baseline (before): rebuild TerminalView + Coordinator + GhosttyHostView + attach + seed + first draw.
        var rebuildTimesUs: [Double] = []
        var rebuildResizes = 0
        for i in 0..<8 {
            while LayoutTransitionGate.shared.active { await Nap.ms(10) }
            let beforeResizes = transport.resizes.withLock { $0.count }
            let start = CACurrentMediaTime()
            let slot = GhosttySlotView(frame: NSRect(origin: .zero, size: size))
            let tv = TerminalView(frame: NSRect(origin: .zero, size: size))
            let coordinator = GhosttyLive.Coordinator(session: session, remembersSize: false)
            coordinator.attach(to: tv)
            installTestSurface(on: tv)
            let host = GhosttyHostView(terminal: tv)
            slot.mount(host)
            root.addSubview(slot)
            host.applySize(size, force: true)
            coordinator.terminalDidAttachSurface(try #require(tv.core.surface))
            // Drain the immediate feed + first render tick.
            await flushMainQueue()
            await flushMainQueue()
            let elapsedUs = (CACurrentMediaTime() - start) * 1_000_000
            let deltaResizes = transport.resizes.withLock { $0.count } - beforeResizes
            if i >= 2 {
                rebuildTimesUs.append(elapsedUs)
                rebuildResizes += deltaResizes
            }
            slot.detach(host)
            slot.removeFromSuperview()
            host.cancelGateSettle()
            coordinator.detach()
        }

        // After: reparent existing pooled GhosttyHostView into a fresh GhosttySlotView + reveal + first draw.
        let pooledSlotInit = GhosttySlotView(frame: NSRect(origin: .zero, size: size))
        let pooledTv = TerminalView(frame: NSRect(origin: .zero, size: size))
        let pooledCoord = GhosttyLive.Coordinator(session: session, remembersSize: false)
        pooledCoord.attach(to: pooledTv)
        installTestSurface(on: pooledTv)
        let pooledHost = GhosttyHostView(terminal: pooledTv)
        pooledSlotInit.mount(pooledHost)
        root.addSubview(pooledSlotInit)
        pooledHost.applySize(size, force: true)
        pooledCoord.terminalDidAttachSurface(try #require(pooledTv.core.surface))
        await flushMainQueue()
        await flushMainQueue()
        _ = pooledCoord.setHidden(true, host: pooledHost)
        pooledSlotInit.detach(pooledHost)
        pooledSlotInit.removeFromSuperview()
        defer {
            pooledHost.cancelGateSettle()
            pooledCoord.detach()
        }

        var reuseTimesUs: [Double] = []
        var reuseResizes = 0
        for i in 0..<8 {
            let beforeResizes = transport.resizes.withLock { $0.count }
            let ticksBefore = pooledTv.renderTickCount
            let start = CACurrentMediaTime()
            let slot = GhosttySlotView(frame: NSRect(origin: .zero, size: size))
            slot.mount(pooledHost)
            root.addSubview(slot)
            _ = pooledCoord.setHidden(false, host: pooledHost)
            pooledHost.applySize(size, force: true)
            pooledCoord.completeReveal()
            await flushMainQueue()
            let elapsedUs = (CACurrentMediaTime() - start) * 1_000_000
            #expect(pooledTv.renderTickCount > ticksBefore)
            let deltaResizes = transport.resizes.withLock { $0.count } - beforeResizes
            if i >= 2 {
                reuseTimesUs.append(elapsedUs)
                reuseResizes += deltaResizes
            }
            _ = pooledCoord.setHidden(true, host: pooledHost)
            slot.detach(pooledHost)
            slot.removeFromSuperview()
        }

        let rebuildMedian = rebuildTimesUs.sorted()[rebuildTimesUs.count / 2]
        let reuseMedian = reuseTimesUs.sorted()[reuseTimesUs.count / 2]
        #expect(reuseResizes == 0)
        #expect(rebuildResizes > 0)
        #expect(reuseMedian <= rebuildMedian * 0.5)
    }

    @Test
    func `GhosttySurfacePool evicts parked map surfaces beyond LivePanePool cap`() async throws {
        _ = NSApplication.shared
        let prevGhostty = TerminalBackend.shared.useGhostty
        TerminalBackend.shared.setUseGhostty(true)
        defer { TerminalBackend.shared.setUseGhostty(prevGhostty) }

        let sessions: [RemoteLiveSession] = (1...7).map { n in
            let t = AutoAckTransport()
            let m = SessionMeta(id: "s-cap-\(n)", provider: .claude, cwd: "/tmp", title: "Cap \(n)",
                                status: .running, exitCode: nil, createdAt: n, updatedAt: n,
                                cliSessionId: nil, skipPermissions: false, worktreePath: nil, usage: nil)
            let s = RemoteLiveSession(meta: m, running: true, transport: t, clientId: "mac-1")
            t.session = s
            return s
        }
        let core = SingleRemoteCore(sessions: sessions)
        let app = AppModel(core: core)
        let oracle = OracleModel(app: app)
        let pool = GhosttySurfacePool.forModel(app)

        let window = NSWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: 640, height: 420),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let hosting = NSHostingView(rootView: AnyView(EmptyView()))
        window.contentView = hosting

        for s in sessions {
            app.noteLivePaneVisible(s.id)
            hosting.rootView = AnyView(
                MapLiveTerminal(session: s, sessionId: s.id, focusToken: 0, autoFocusOnAppear: false)
                    .environment(app)
                    .environment(oracle)
                    .frame(width: 640, height: 420)
            )
            hosting.layoutSubtreeIfNeeded()
            await Nap.ms(20)
        }
        // Close the final panel so all entries are parked.
        hosting.rootView = AnyView(EmptyView())
        hosting.layoutSubtreeIfNeeded()
        await Nap.ms(20)

        #expect(app.livePanes.entries.count == app.livePanes.cap)
        #expect(pool.liveSurfaceCount <= app.livePanes.cap)

        // Closing sessions tears their parked surfaces down with no terminal view mounted.
        for s in sessions { core.kill(s.id) }
        app.refresh()
        #expect(app.livePanes.entries.isEmpty)
        #expect(pool.liveSurfaceCount == 0)
    }

    @Test
    func `Settled session panel remembers its grid, split and sliding panels do not, and a resumed session is pooled again`() async throws {
        _ = NSApplication.shared
        let prevGhostty = TerminalBackend.shared.useGhostty
        TerminalBackend.shared.setUseGhostty(true)
        let prevGrid = TerminalGrid.spawn
        defer {
            TerminalBackend.shared.setUseGhostty(prevGhostty)
            TerminalGrid.remember(cols: prevGrid.cols, rows: prevGrid.rows)
        }
        let transport = AutoAckTransport(), resumedTransport = AutoAckTransport()
        let meta = SessionMeta(id: "s-panel-grid", provider: .claude, cwd: "/tmp", title: "Panel grid",
                               status: .running, exitCode: nil, createdAt: 1, updatedAt: 1,
                               cliSessionId: nil, skipPermissions: false, worktreePath: nil, usage: nil)
        let session = RemoteLiveSession(meta: meta, running: true, transport: transport, clientId: "mac-1")
        transport.session = session
        let core = SingleRemoteCore(sessions: [session])
        let app = AppModel(core: core)
        let oracle = OracleModel(app: app)
        app.showingAgentMap = true

        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 960, height: 640),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.orderBack(nil)
        defer { window.close() }
        let hosting = NSHostingView(rootView: AnyView(EmptyView()))
        window.contentView = hosting
        func show(width: CGFloat, height: CGFloat = 400, sliding: Bool = false, split: Bool = false) async {
            hosting.rootView = AnyView(
                AgentMapTerminal(sessionId: meta.id, focusToken: 0, deferResize: sliding, split: split)
                    .frame(width: width, height: height)
                    .environment(app).environment(oracle))
            hosting.layoutSubtreeIfNeeded()
            await Nap.ms(80)
        }
        func spawn() -> [Int] { [TerminalGrid.spawn.cols, TerminalGrid.spawn.rows] }
        // Other suites arm the process-wide LayoutTransitionGate, which delays a resize.
        func eventually(_ met: () -> Bool) async -> Bool {
            for _ in 0..<200 where !met() { await Nap.ms(20) }
            return met()
        }

        // Mounted while the panel slides: the pty is sized, the spawn size is untouched.
        TerminalGrid.remember(cols: 33, rows: 11)
        await show(width: 640, sliding: true)
        let host = try #require(findHost(in: hosting))
        installTestSurface(on: host.terminal)
        host.terminal.fitToSize(force: true)
        await Nap.ms(60)
        #expect(await eventually { session.appliedGrid().map { [$0.cols, $0.rows] } == [80, 25] })
        #expect(spawn() == [33, 11])

        // Settled at that same size: no resize follows, yet the grid is remembered.
        await show(width: 640)
        #expect(await eventually { spawn() == [80, 25] })
        // Settled at another size.
        await show(width: 800)
        #expect(await eventually { spawn() == [100, 25] })
        // A split half resizes the pty without becoming the spawn size.
        await show(width: 400, split: true)
        #expect(await eventually { session.appliedGrid()?.cols == 50 })
        #expect(spawn() == [100, 25])
        // Nor does the shorter terminal above an open shell area.
        let shellsShown = app.bottomTerminalShown
        app.bottomTerminalShown = true
        await show(width: 720, height: 240)
        #expect(await eventually { session.appliedGrid()?.cols == 90 })
        #expect(spawn() == [100, 25])
        app.bottomTerminalShown = shellsShown

        // A resume mints a new live session behind the id: pooled again, the old surface gone.
        let resumed = RemoteLiveSession(meta: meta, running: true, transport: resumedTransport, clientId: "mac-1")
        resumedTransport.session = resumed
        core.liveMap.withLock { $0[meta.id] = resumed }
        app.refresh()
        await show(width: 800)
        #expect(app.livePanes.entries.map { $0.session === resumed } == [true])
        #expect(GhosttySurfacePool.forModel(app).liveSurfaceCount == 1)
    }
}
