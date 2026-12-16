@testable import GhosttyTerminal
#if canImport(AppKit) && !canImport(UIKit)
    import AppKit
#endif
import Foundation
import Testing

@MainActor
@Suite(.serialized)
struct TerminalLifecycleTests {
    @Test
    func `failed surface creation does not retain bridge`() {
        let controller = TerminalController()
        let bridge = TerminalCallbackBridge()

        let surface = controller.createSurface(
            bridge: bridge,
            configuration: .init()
        ) { _ in }

        #expect(surface == nil)
        #expect(controller.retainedBridgeCount == 0)
    }

    @Test
    func `switching controllers removes bridge from old controller`() {
        let oldController = TerminalController()
        let newController = TerminalController()
        let coordinator = TerminalSurfaceCoordinator()

        coordinator.isAttached = { false }
        oldController.retain(coordinator.bridge)
        #expect(oldController.retainedBridgeCount == 1)

        coordinator.controller = oldController
        #expect(oldController.retainedBridgeCount == 0)

        oldController.retain(coordinator.bridge)
        #expect(oldController.retainedBridgeCount == 1)

        coordinator.controller = newController

        #expect(oldController.retainedBridgeCount == 0)
        #expect(newController.retainedBridgeCount == 0)
    }

    @Test
    func `free surface removes retained bridge`() {
        let controller = TerminalController()
        let coordinator = TerminalSurfaceCoordinator()

        coordinator.isAttached = { false }
        coordinator.controller = controller

        controller.retain(coordinator.bridge)
        #expect(controller.retainedBridgeCount == 1)

        coordinator.freeSurface()

        #expect(controller.retainedBridgeCount == 0)
    }

    @Test
    func `wakeup ticks and reaches every surface on a shared controller`() {
        let controller = TerminalController()
        let first = TerminalSurfaceCoordinator()
        let second = TerminalSurfaceCoordinator()
        var reached: [String] = []

        controller.addWakeupObserver(first) { reached.append("first") }
        controller.addWakeupObserver(second) { reached.append("second") }
        controller.handleWakeup()

        #expect(reached.sorted() == ["first", "second"])
    }

    @Test
    func `tearing down one surface keeps the others' wakeups`() {
        let controller = TerminalController()
        let closing = TerminalSurfaceCoordinator()
        let staying = TerminalSurfaceCoordinator()
        var stayingWakeups = 0

        closing.isAttached = { false }
        closing.controller = controller
        controller.addWakeupObserver(closing) {}
        controller.addWakeupObserver(staying) { stayingWakeups += 1 }

        closing.freeSurface()
        controller.handleWakeup()

        #expect(controller.wakeupObserverCount == 1)
        #expect(stayingWakeups == 1)
    }

    @Test
    func `a coordinator that deinits leaves no wakeup behind`() {
        let controller = TerminalController()
        var coordinator: TerminalSurfaceCoordinator? = TerminalSurfaceCoordinator()

        coordinator?.isAttached = { false }
        coordinator?.controller = controller
        controller.addWakeupObserver(coordinator!) {}
        coordinator = nil

        #expect(controller.wakeupObserverCount == 0)
    }

    @Test
    func `application active state controls immediate ticks`() async {
        let coordinator = TerminalSurfaceCoordinator()
        var renders = 0

        coordinator.isAttached = { true }
        coordinator.onPostRender = {
            renders += 1
        }

        coordinator.setApplicationActive(false)
        coordinator.requestImmediateTick()
        await Task.yield()

        #expect(renders == 0)

        coordinator.setApplicationActive(true)
        await Task.yield()

        #expect(renders == 1)
    }

    #if canImport(AppKit) && !canImport(UIKit)
        private func makeTestSurface(
            onSetSize: @escaping (UInt32, UInt32) -> Void = { _, _ in },
            onSetContentScale: @escaping (Double, Double) -> Void = { _, _ in },
            onDraw: @escaping () -> Void = {},
            cellWidth: UInt32 = 16,
            cellHeight: UInt32 = 32
        ) -> TerminalSurface {
            var lastWidth: UInt32 = 800
            var lastHeight: UInt32 = 600
            return TerminalSurface(testHooks: .init(
                setContentScale: onSetContentScale,
                setSize: { w, h in
                    lastWidth = w
                    lastHeight = h
                    onSetSize(w, h)
                },
                size: {
                    let cols = UInt16(max(1, lastWidth / cellWidth))
                    let rows = UInt16(max(1, lastHeight / cellHeight))
                    return TerminalGridMetrics(
                        columns: cols,
                        rows: rows,
                        widthPixels: lastWidth,
                        heightPixels: lastHeight,
                        cellWidthPixels: cellWidth,
                        cellHeightPixels: cellHeight
                    )
                },
                refresh: {},
                draw: onDraw
            ))
        }

        private func drainMainQueue(delayMs: Int = 0) async {
            await withCheckedContinuation { cont in
                if delayMs > 0 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delayMs)) {
                        cont.resume()
                    }
                } else {
                    DispatchQueue.main.async {
                        cont.resume()
                    }
                }
            }
        }

        @Test
        func `unchanged metrics skip C size sync and Metal drawable churn while resize, scale, and force sync once`() {
            let controller = TerminalController()
            let view = AppTerminalView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
            var scale = 2.0
            var setSizeCalls = 0
            var setScaleCalls = 0
            view.core.isAttached = { true }
            view.core.scaleFactor = { scale }
            view.core.controller = controller
            view.core.surface = makeTestSurface(
                onSetSize: { _, _ in setSizeCalls += 1 },
                onSetContentScale: { _, _ in
                    setScaleCalls += 1
                    // Simulate libghostty firing GHOSTTY_ACTION_CELL_SIZE synchronously during scale change.
                    view.core.bridge.onCellSizeChange?(14, 28)
                }
            )

            // Initial sync establishes cached metrics and Metal drawableSize.
            view.fitToSize()
            #expect(setSizeCalls == 1)
            #expect(setScaleCalls == 1)
            #expect(view.metricsSyncCount == 1)
            #expect(view.metalDrawableUpdateCount == 1)

            // Repeated no-op layout / fitToSize / same-size setFrameSize passes produce 0 churn.
            for _ in 0 ..< 5 {
                view.fitToSize()
                view.layout()
                view.setFrameSize(view.frame.size)
            }
            #expect(setSizeCalls == 1)
            #expect(setScaleCalls == 1)
            #expect(view.metricsSyncCount == 1)
            #expect(view.metalDrawableUpdateCount == 1)

            // A single real frame resize followed by layout + fitToSize syncs exactly once.
            view.setFrameSize(NSSize(width: 520, height: 360))
            view.layout()
            view.fitToSize()
            #expect(setSizeCalls == 2)
            #expect(view.metricsSyncCount == 2)
            #expect(view.metalDrawableUpdateCount == 2)

            // Explicit forced resync (zoom / manual Cmd+Shift+R) re-runs C metrics sync without
            // reassigning an already-matching CAMetalLayer.drawableSize.
            view.fitToSize(force: true)
            #expect(setSizeCalls == 3)
            #expect(view.metricsSyncCount == 3)
            #expect(view.metalDrawableUpdateCount == 2)

            // Display scale change invalidates cached metrics once (even with re-entrant cell-size callback)
            // and updates drawableSize once.
            scale = 1.0
            view.fitToSize()
            view.fitToSize()
            #expect(setSizeCalls == 4)
            #expect(setScaleCalls == 4)
            #expect(view.metricsSyncCount == 4)
            #expect(view.metalDrawableUpdateCount == 3)
        }

        @Test
        func `shared controller coalesces app ticks per turn and skips idle sibling redraws on surface wakeups`() async {
            let controller = TerminalController()
            var drawsA = 0
            var drawsB = 0

            let viewA = AppTerminalView(frame: NSRect(x: 0, y: 0, width: 400, height: 400))
            let viewB = AppTerminalView(frame: NSRect(x: 400, y: 0, width: 400, height: 400))
            viewA.core.isAttached = { true }
            viewB.core.isAttached = { true }
            viewA.core.controller = controller
            viewB.core.controller = controller
            viewA.core.surface = makeTestSurface(onDraw: { drawsA += 1 })
            viewB.core.surface = makeTestSurface(onDraw: { drawsB += 1 })
            controller.addWakeupObserver(viewA.core) { [weak viewA] in viewA?.core.requestImmediateTick() }
            controller.addWakeupObserver(viewB.core) { [weak viewB] in viewB?.core.requestImmediateTick() }

            // Both surfaces ticking in the same runloop turn coalesce controller.tick() to once.
            let appTicksBeforeDual = controller.appTickCount
            viewA.requestRedraw()
            viewB.requestRedraw()
            await drainMainQueue()
            #expect(drawsA == 1)
            #expect(drawsB == 1)
            #expect(controller.appTickCount == appTicksBeforeDual + 1)

            // Let appTickedThisTurn reset before next turn.
            await drainMainQueue()

            // A surface-targeted wakeup (e.g. GHOSTTY_ACTION_RENDER on streaming sibling A)
            // redraws A and does NOT redraw idle sibling B, nor re-tick the app per surface.
            let appTicksBeforeWakeup = controller.appTickCount
            controller.onTickForTesting = { [weak controller, weak viewA] in
                controller?.noteSurfaceActionDispatched()
                viewA?.core.bridge.onRenderRequest?()
            }
            controller.handleWakeup()
            await drainMainQueue()
            #expect(drawsA == 2)
            #expect(drawsB == 1)
            #expect(controller.appTickCount == appTicksBeforeWakeup + 1)

            // Non-render surface action on A (e.g. title/scrollbar) wakes neither idle B nor A.
            controller.onTickForTesting = { [weak controller] in
                controller?.noteSurfaceActionDispatched()
            }
            controller.handleWakeup()
            await drainMainQueue()
            #expect(drawsA == 2)
            #expect(drawsB == 1)

            controller.onTickForTesting = nil
            controller.removeWakeupObserver(viewA.core)
            controller.removeWakeupObserver(viewB.core)
        }
    #endif
}
