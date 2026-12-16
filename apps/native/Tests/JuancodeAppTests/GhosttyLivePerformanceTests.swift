import AppKit
import Foundation
@testable import GhosttyTerminal
import JuancodeCore
import SwiftUI
import Testing
@testable import JuancodeApp

@MainActor
@Suite(.serialized)
struct GhosttyLivePerformanceTests {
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
}
