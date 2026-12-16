import AppKit
import Foundation
@testable import GhosttyTerminal
import JuancodeClient
import JuancodeCore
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
}
