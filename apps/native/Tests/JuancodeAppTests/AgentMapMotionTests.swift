import Foundation
import Testing
@testable import JuancodeCore
import JuancodeWire
@testable import JuancodeApp

/// Map motion (juancode-l4im.36): every one-shot motion has an end the canvas wakes for, so
/// an idle map's timeline pauses, and Reduce Motion records nothing.
@MainActor @Suite struct AgentMapMotionTests {
    private func pebble(_ id: String, _ state: MapState) -> MapSession {
        MapSession(id: id, seatKey: id, title: id, role: nil, status: MapStatus(state: state, processGone: false),
                   predecessors: [], children: [], subchains: [])
    }

    private func scene(_ map: AgentMap) -> AgentMapScene {
        AgentMapLayoutCache().scene(for: map, store: MapSeatStore(defaults: UserDefaults(suiteName: "motion-\(UUID())")!))
    }

    /// A newly sent handoff's dot lands after the travel time; past that nothing is in flight,
    /// so the timeline stops instead of running until the next unrelated change.
    @Test func handoffDotLandsAndStops() {
        let sent = Date(timeIntervalSince1970: 1_000_000)
        let ms = Int(sent.timeIntervalSince1970 * 1000)
        let h = ChainHandoff(id: "h1", chainSlug: "c", source: .session("a"), target: .session("b"), summary: "retry",
                             createdAt: ms, updatedAt: ms, delivery: .sent)
        let s = scene(AgentMap(chains: [], unchained: [pebble("a", .idle), pebble("b", .idle)],
                               links: [MapLink(from: "a", to: "b", kind: .handoff(h))]))
        let travel = Double(AgentMapScene.handoffTravel) / 1000
        #expect(s.handoffLanding(after: sent.addingTimeInterval(0.1)) == sent.addingTimeInterval(travel))
        #expect(s.handoffLanding(after: sent.addingTimeInterval(travel + 0.01)) == nil)
    }

    /// The first look animates nothing; a change animates once and then ends; Reduce Motion never animates.
    @Test func transitionsEndAndReduceMotionSkipsThem() {
        let motion = PebbleMotion()
        let t0 = Date()
        let starting = scene(AgentMap(chains: [], unchained: [pebble("a", .working)], links: []))
        #expect(motion.update(starting.pebbles, now: t0, animate: true) == nil)
        let idle = scene(AgentMap(chains: [], unchained: [pebble("a", .idle)], links: []))
        let end = motion.update(idle.pebbles, now: t0, animate: true)
        #expect(end == t0.addingTimeInterval(0.18))
        #expect(motion.update(idle.pebbles, now: t0.addingTimeInterval(0.2), animate: true) == nil)

        let still = PebbleMotion()
        still.update(starting.pebbles, now: t0, animate: false)
        #expect(still.update(idle.pebbles, now: t0, animate: false) == nil)
    }

    /// A handoff (juancode-m3mt.26) splits the successor off the source it replaced, in place of
    /// a settle, ends after the tween's length on the same seat, and Reduce Motion skips it.
    @Test func handoffSplitsSuccessorFromItsSourceThenEnds() {
        func successor(_ id: String, of old: String, _ seat: String, _ state: MapState) -> MapSession {
            var s = pebble(id, state)
            s.seatKey = seat
            s.predecessors = [old]
            return s
        }
        let t0 = Date()
        let cache = AgentMapLayoutCache(), store = MapSeatStore(defaults: UserDefaults(suiteName: "split-\(UUID())")!)
        let before = cache.scene(for: AgentMap(chains: [], unchained: [pebble("a", .working), pebble("x", .idle)], links: []),
                                 store: store)
        let after = cache.scene(for: AgentMap(chains: [], unchained: [successor("b", of: "a", "a", .starting), pebble("x", .idle),
                                                           successor("d", of: "gone", "gone", .starting)], links: []),
                                store: store)
        let motion = PebbleMotion()
        motion.update(before.pebbles, now: t0, animate: true)
        let end = motion.update(after.pebbles, now: t0, animate: true)
        #expect(motion.splits == ["b": .init(source: "a", from: MapStatus(state: .working, processGone: false), start: t0)])
        // The successor splits instead of settling; one whose source was never on the map just settles.
        #expect(motion.changes["b"] == nil && motion.changes["d"]?.kind == .settle)
        #expect(end == t0.addingTimeInterval(max(PebbleMotion.Split.duration, 0.32)))
        #expect(motion.nextWake(after: t0.addingTimeInterval(0.33)) == t0.addingTimeInterval(PebbleMotion.Split.duration))
        // The successor holds the source's seat: the split ends in the normal layout.
        #expect(after.pebbles.first { $0.session.id == "b" }?.center == before.pebbles.first { $0.session.id == "a" }?.center)
        motion.update(after.pebbles, now: t0.addingTimeInterval(PebbleMotion.Split.duration), animate: true)
        #expect(motion.splits.isEmpty)

        let still = PebbleMotion()
        still.update(before.pebbles, now: t0, animate: false)
        still.update(after.pebbles, now: t0, animate: false)
        #expect(still.splits.isEmpty)
    }

    /// Entering Failed shakes once for 240 ms and the wake covers it; a pebble already failed,
    /// or any change under Reduce Motion, records no shake.
    @Test func failedEntryShakesOnceThenEnds() {
        let motion = PebbleMotion()
        let t0 = Date()
        let working = scene(AgentMap(chains: [], unchained: [pebble("a", .working)], links: []))
        let failed = scene(AgentMap(chains: [], unchained: [pebble("a", .failed)], links: []))
        motion.update(working.pebbles, now: t0, animate: true)
        #expect(motion.update(failed.pebbles, now: t0, animate: true) == t0.addingTimeInterval(PebbleMotion.shakeDuration))
        #expect(motion.shakes["a"] == t0)
        #expect(abs((PebbleMotion.shakeProgress(since: t0, at: t0.addingTimeInterval(0.12)) ?? 0) - 0.5) < 1e-6)
        #expect(motion.nextWake(after: t0.addingTimeInterval(0.2)) == t0.addingTimeInterval(PebbleMotion.shakeDuration))
        motion.update(failed.pebbles, now: t0.addingTimeInterval(0.25), animate: true)
        #expect(motion.shakes.isEmpty)
        #expect(motion.nextWake(after: t0.addingTimeInterval(0.25)) == nil)

        let still = PebbleMotion()
        still.update(working.pebbles, now: t0, animate: false)
        still.update(failed.pebbles, now: t0, animate: false)
        #expect(still.shakes.isEmpty)
    }

    /// Working, needs you, starting and stalled loop whenever visible, with no selection; idle,
    /// done, exited and failed never keep the timeline awake; Reduce Motion moves nothing.
    @Test func movingLayerHoldsOnlyVisibleLoopsAndNothingUnderReduceMotion() {
        let all = MapState.allCases.map { pebble($0.rawValue, $0) }
        let s = scene(AgentMap(chains: [], unchained: all, links: []))
        #expect(PebbleMotion.movingLayer(s.pebbles, reduceMotion: false) { _ in true }
            == ["working", "needsYou", "starting", "stalled"])
        #expect(PebbleMotion.movingLayer(s.pebbles, reduceMotion: false) { $0.session.id != "stalled" }
            == ["working", "needsYou", "starting"])
        #expect(PebbleMotion.movingLayer(s.pebbles, reduceMotion: true) { _ in true }.isEmpty)
    }

    /// The scene is cached (juancode-3rvh.4) but never stale: a state change alone, which moves
    /// no seat, still reaches the next scene, and an unchanged map returns the cached one.
    @Test func sceneCacheFollowsStateChanges() {
        let cache = AgentMapLayoutCache()
        let store = MapSeatStore(defaults: UserDefaults(suiteName: "motion-\(UUID())")!)
        let busy = AgentMap(chains: [], unchained: [pebble("a", .working)], links: [])
        let first = cache.scene(for: busy, store: store)
        #expect(cache.scene(for: busy, store: store).pebbles.map(\.session) == first.pebbles.map(\.session))
        let idle = cache.scene(for: AgentMap(chains: [], unchained: [pebble("a", .idle)], links: []), store: store)
        #expect(idle.pebbles.map(\.session.status.state) == [.idle])
        #expect(idle.pebbles.map(\.center) == first.pebbles.map(\.center))
    }

    /// A fly-to starts where the camera was and lands exactly on the target.
    @Test func flightLandsOnTarget() {
        let size = CGSize(width: 800, height: 600)
        let from = AgentMapCamera(zoom: 0.62, offset: CGPoint(x: 10, y: 20))
        let to = AgentMapCamera(zoom: 1, offset: CGPoint(x: -400, y: 90))
        let f = CameraFlight(from: from, start: Date(timeIntervalSince1970: 0))
        let first = f.camera(at: f.start, to: to, in: size)
        #expect(abs(first.zoom - from.zoom) < 1e-9 && abs(first.offset.x - from.offset.x) < 1e-6)
        #expect(f.camera(at: f.end, to: to, in: size) == to)
        let mid = f.camera(at: f.start.addingTimeInterval(CameraFlight.duration / 2), to: to, in: size)
        #expect(mid.zoom > from.zoom && mid.zoom < to.zoom)
    }

    /// The rescue flight that rides a panel slide follows SwiftUI's `.easeOut` Bézier (0, 0, 0.58, 1):
    /// pinned ends, monotonic, and a different curve from the cubic the other flights use.
    @Test func panelEaseOutCurveIsMonotonicAndPinned() {
        let c = CameraFlight.Curve.panelEaseOut
        #expect(c.ease(0) == 0 && c.ease(1) == 1)
        var last = 0.0
        for i in 1...100 {
            let k = c.ease(Double(i) / 100)
            #expect(k >= last && k <= 1)
            last = k
        }
        #expect(c.ease(0.5) > 0.5)
        #expect(abs(c.ease(0.5) - CameraFlight.Curve.cubicOut.ease(0.5)) > 0.01)
    }

    /// Selection brackets and chain focus (juancode-l4im.59) ease to done and stay there, so the
    /// timeline can pause; Reduce Motion (no start) is done at once.
    @Test func highlightEaseEndsAndReduceMotionIsDone() {
        let t0 = Date()
        let d = HighlightEase.focusDuration
        #expect(HighlightEase.progress(nil, t0, d) == 1)
        #expect(HighlightEase.progress(.distantFuture, t0, d) == 0)
        #expect(HighlightEase.progress(t0, t0, d) == 0)
        let mid = HighlightEase.progress(t0, t0 + d / 2, d)
        #expect(mid > 0.5 && mid < 1)
        #expect(HighlightEase.progress(t0, t0 + d, d) == 1)
        #expect(HighlightEase.progress(t0, t0 + 10, d) == 1)
    }

    /// Rapid clicks interrupting a CameraFlight chain cleanly from the current in-flight camera
    /// rather than snapping back; Reduce Motion skips the flight entirely.
    @Test func interruptedCameraFlightChainsFromInFlightPosition() {
        let size = CGSize(width: 800, height: 600)
        let a = AgentMapCamera(zoom: 0.62, offset: CGPoint(x: 0, y: 0))
        let b = AgentMapCamera(zoom: 1.0, offset: CGPoint(x: -300, y: 120))
        let c = AgentMapCamera(zoom: 1.27, offset: CGPoint(x: 240, y: -180))
        let t0 = Date(timeIntervalSince1970: 100)

        let first = CameraFlight.chain(from: nil, currentTarget: a, to: b, in: size, at: t0, animate: true)
        #expect(first != nil)
        let tMid = t0.addingTimeInterval(CameraFlight.duration / 2)
        let midCam = first!.camera(at: tMid, to: b, in: size)

        let second = CameraFlight.chain(from: first, currentTarget: b, to: c, in: size, at: tMid, animate: true)
        #expect(second != nil)
        #expect(second?.from == midCam)
        let atSwitch = second!.camera(at: tMid, to: c, in: size)
        #expect(abs(atSwitch.zoom - midCam.zoom) < 1e-9)
        #expect(abs(atSwitch.offset.x - midCam.offset.x) < 1e-6)
        #expect(second!.camera(at: second!.end, to: c, in: size) == c)

        // Reduce Motion and no-op flights produce nil.
        #expect(CameraFlight.chain(from: first, currentTarget: b, to: c, in: size, at: tMid, animate: false) == nil)
        #expect(CameraFlight.chain(from: nil, currentTarget: a, to: a, in: size, at: t0, animate: true) == nil)
    }

    /// An auto-fitted camera eases to a new fit on a layout change (juancode-m3mt.9): from the
    /// old fit, over the layout tween's remaining time; a resize, a manual camera, an unchanged
    /// fit and Reduce Motion all leave the camera to follow at once.
    @Test func autoFitEasesOnLayoutChangeButNotOnResize() {
        let size = CGSize(width: 800, height: 600)
        let a = CameraFlight.AutoFit(camera: AgentMapCamera(zoom: 0.9, offset: CGPoint(x: 10, y: 20)), size: size)
        let b = CameraFlight.AutoFit(camera: AgentMapCamera(zoom: 0.6, offset: CGPoint(x: 80, y: 40)), size: size)
        let t0 = Date(timeIntervalSince1970: 100)

        let flight = CameraFlight.fitFlight(from: a, to: b, active: nil, at: t0, animate: true)
        #expect(flight?.from == a.camera)
        #expect(flight?.duration == CameraFlight.duration)

        // Mid layout tween it lands with the tween.
        let landing = t0.addingTimeInterval(0.3)
        let tweened = CameraFlight.fitFlight(from: a, to: b, active: nil, at: t0, animate: true, landing: landing)
        #expect(tweened?.end == landing)

        var resized = b
        resized.size = CGSize(width: 700, height: 600)
        #expect(CameraFlight.fitFlight(from: a, to: resized, active: nil, at: t0, animate: true) == nil)
        #expect(CameraFlight.fitFlight(from: nil, to: b, active: nil, at: t0, animate: true) == nil)
        #expect(CameraFlight.fitFlight(from: a, to: nil, active: nil, at: t0, animate: true) == nil)
        #expect(CameraFlight.fitFlight(from: a, to: a, active: nil, at: t0, animate: true) == nil)
        #expect(CameraFlight.fitFlight(from: a, to: b, active: nil, at: t0, animate: false) == nil)
    }

    /// Leavers shrink out on tween frames (juancode-m3mt.10): a closed chain and a departed
    /// worker draw as `leavers`, never as hittable `pebbles`, and are gone once the tween lands.
    @Test func leaversDrawOnTweenFramesOnlyAndAreNeverHittable() throws {
        let cache = AgentMapLayoutCache()
        let store = MapSeatStore(defaults: UserDefaults(suiteName: "leavers-\(UUID())")!)
        let before = AgentMapLowZoomTests.map
        let t0 = Date(timeIntervalSince1970: 100)
        _ = cache.scene(for: before, store: store, animate: true, now: t0)
        var after = before
        after.chains.removeAll { $0.slug == "drive" }
        after.chains[1].roots[0].children.removeLast()
        let gone = Set(before.sessions.map(\.id)).subtracting(after.sessions.map(\.id))
        _ = cache.scene(for: after, store: store, animate: true, now: t0)
        for zoom in [1.0, 0.1] {
            let mid = cache.frame(at: t0.addingTimeInterval(0.1))
            #expect(Set(mid.leavers.map(\.session.id)) == gone)
            #expect(mid.leavers.allSatisfy { ($0.leaving ?? 0) > 0 })
            #expect(Set(mid.pebbles.map(\.session.id)).isDisjoint(with: gone))
            #expect(!mid.rimTabs.contains { $0.chain == "drive" })
            #expect(cache.frame(at: t0.addingTimeInterval(1)).leavers.isEmpty)
        }
    }

    /// Finishing a working pebble triggers a bounded recently-finished window that expires cleanly.
    @Test func recentlyFinishedWindowExpires() {
        let motion = PebbleMotion()
        let t0 = Date(timeIntervalSince1970: 1_000)
        let working = [AgentMapScene.Pebble(session: pebble("w1", .working), center: .zero, diameter: 42)]
        let done = [AgentMapScene.Pebble(session: pebble("w1", .done), center: .zero, diameter: 42)]
        motion.update(working, now: t0, animate: true)
        let wake = motion.update(done, now: t0, animate: true)
        #expect(wake == t0.addingTimeInterval(PebbleMotion.recentFinishDuration))
        #expect(motion.recentlyFinished(at: t0.addingTimeInterval(1)).contains("w1"))
        #expect(!motion.recentlyFinished(at: t0.addingTimeInterval(PebbleMotion.recentFinishDuration + 0.1)).contains("w1"))
        #expect(motion.update(done, now: t0.addingTimeInterval(PebbleMotion.recentFinishDuration + 0.1), animate: true) == nil)
    }

    /// Dispatch stems cover both group hollows and leaf children; directional flows reflect agent
    /// states, focus highlights upstream + downstream trees while dimming unrelated links, idle
    /// maps stay paused, and Reduce Motion disables all looping pulses.
    @Test func linkFlowPlanDirectionsHighlightingIdleAndReduceMotion() {
        func session(_ id: String, _ state: MapState, children: [MapSession] = []) -> MapSession {
            MapSession(id: id, seatKey: id, title: id, role: nil,
                       status: MapStatus(state: state, processGone: false),
                       predecessors: [], children: children, subchains: [])
        }
        // Tree: root -> (subLead -> [wWork, wAsk, wDone], idleBranch -> [wIdle])
        let wWork = session("wWork", .working)
        let wAsk = session("wAsk", .needsYou)
        let wDone = session("wDone", .done)
        let wStart = session("wStart", .starting)
        let subLead = session("subLead", .idle, children: [wWork, wAsk, wDone, wStart])
        let wIdle = session("wIdle", .idle)
        let idleBranch = session("idleBranch", .idle, children: [wIdle])
        let root = session("root", .idle, children: [subLead, idleBranch])
        let h = ChainHandoff(id: "h1", chainSlug: "c", source: .session("wWork"), target: .session("wIdle"),
                             summary: "pass", createdAt: 1, updatedAt: 1, delivery: .sent)
        let activeScene = scene(AgentMap(chains: [], unchained: [root],
                                         links: [MapLink(from: "wWork", to: "wIdle", kind: .handoff(h))]))

        // Both group stems (root -> subLead) and leaf links (subLead -> wWork) are generated.
        #expect(activeScene.stems.contains { $0.fromId == "root" && $0.toId == "subLead" && $0.isGroup })
        #expect(activeScene.stems.contains { $0.fromId == "subLead" && $0.toId == "wWork" && !$0.isGroup })

        let plan = LinkFlowPlan.build(scene: activeScene, focusId: nil, chainFocus: nil,
                                      recentlyFinished: ["wDone"], animate: true)
        func stemFlow(_ from: String, _ to: String) -> LinkFlowPlan.StemFlow? {
            zip(activeScene.stems, plan.stems).first { $0.0.fromId == from && $0.0.toId == to }?.1
        }
        #expect(plan.hasLoopingFlow)
        #expect(stemFlow("subLead", "wWork")?.direction == .forward)
        #expect(stemFlow("subLead", "wStart")?.direction == .forward)
        #expect(stemFlow("subLead", "wAsk")?.direction == .reverse)
        #expect(stemFlow("subLead", "wDone")?.direction == .reverse)
        #expect(stemFlow("idleBranch", "wIdle")?.direction == nil)
        #expect(plan.handoffs["h1"]?.continuous == true)

        // Focusing subLead highlights upstream (root -> subLead) and downstream (subLead -> children),
        // while dimming unrelated links (root -> idleBranch, idleBranch -> wIdle).
        let focused = LinkFlowPlan.build(scene: activeScene, focusId: "subLead", chainFocus: nil,
                                         recentlyFinished: [], animate: true)
        func focusedFlow(_ from: String, _ to: String) -> LinkFlowPlan.StemFlow? {
            zip(activeScene.stems, focused.stems).first { $0.0.fromId == from && $0.0.toId == to }?.1
        }
        #expect(focusedFlow("root", "subLead")?.emphasis == .highlighted)
        #expect(focusedFlow("root", "subLead")?.pulses == 2)
        #expect(focusedFlow("subLead", "wWork")?.emphasis == .highlighted)
        #expect(focusedFlow("subLead", "wDone")?.emphasis == .highlighted)
        #expect(focusedFlow("subLead", "wDone")?.direction == .reverse)
        #expect(focusedFlow("root", "idleBranch")?.emphasis == .dimmed)
        #expect(focusedFlow("idleBranch", "wIdle")?.emphasis == .dimmed)

        // Reduce Motion disables all looping pulses while keeping static emphasis.
        let reduced = LinkFlowPlan.build(scene: activeScene, focusId: "subLead", chainFocus: nil,
                                         recentlyFinished: ["wDone"], animate: false)
        #expect(!reduced.hasLoopingFlow)
        #expect(reduced.stems.allSatisfy { $0.direction == nil && $0.pulses == 0 })
        #expect(reduced.handoffs["h1"]?.continuous == false)
        let reducedStem = zip(activeScene.stems, reduced.stems).first { $0.0.fromId == "root" && $0.0.toId == "subLead" }?.1
        #expect(reducedStem?.emphasis == .highlighted)

        // Idle map with no active states, no open handoffs, no focus stays completely paused.
        let idleRoot = session("r", .idle, children: [session("c1", .idle), session("c2", .done)])
        let idleScene = scene(AgentMap(chains: [], unchained: [idleRoot], links: []))
        let idlePlan = LinkFlowPlan.build(scene: idleScene, focusId: nil, chainFocus: nil,
                                          recentlyFinished: [], animate: true)
        #expect(!idlePlan.hasLoopingFlow)
        #expect(idlePlan.stems.allSatisfy { $0.direction == nil && $0.pulses == 0 })
    }

    /// Map panel open/close/beside/Focus motion: Reduce Motion yields an instant transition,
    /// opening/closing slides at target bounds without deferring resize, and resizing an
    /// already-open session panel (beside push or Work/Focus toggle) defers PTY resize until
    /// after the animation settles.
    @Test func panelMotionRespectsReduceMotionAndDefersResizeOnlyWhenResizingOpenSession() {
        #expect(AgentMapPanelMotion.animation(reduceMotion: false) != nil)
        #expect(AgentMapPanelMotion.animation(reduceMotion: true) == nil)
        #expect(Double(AgentMapPanelMotion.settleDelayMs) > AgentMapPanelMotion.duration * 1000)
        #expect(Double(AgentMapPanelMotion.gateDurationMs) > AgentMapPanelMotion.duration * 1000)
        #expect(AgentMapPanelMotion.gateDurationMs < AgentMapPanelMotion.settleDelayMs)

        let closed = AgentMapPanelMotion(sessionOpen: false, tab: nil, panelWidth: .work)
        let sessionWork = AgentMapPanelMotion(sessionOpen: true, tab: nil, panelWidth: .work)
        let sessionFocus = AgentMapPanelMotion(sessionOpen: true, tab: nil, panelWidth: .focus)
        let sessionBesidePrs = AgentMapPanelMotion(sessionOpen: true, tab: .prs, panelWidth: .work)
        let sessionBesideTickets = AgentMapPanelMotion(sessionOpen: true, tab: .tickets, panelWidth: .work)
        let prsOnly = AgentMapPanelMotion(sessionOpen: false, tab: .prs, panelWidth: .work)

        // Initial mount, open, close, and unchanged state (drags / window resizes) do not defer.
        #expect(!sessionWork.defersTerminalResize(from: nil, reduceMotion: false))
        #expect(!sessionWork.defersTerminalResize(from: closed, reduceMotion: false))
        #expect(!closed.defersTerminalResize(from: sessionWork, reduceMotion: false))
        #expect(!sessionWork.defersTerminalResize(from: sessionWork, reduceMotion: false))
        #expect(!prsOnly.defersTerminalResize(from: sessionBesidePrs, reduceMotion: false))
        #expect(!sessionBesidePrs.defersTerminalResize(from: prsOnly, reduceMotion: false))

        // Beside push, beside close, tab width change beside session, and Work/Focus toggle defer.
        #expect(sessionBesidePrs.defersTerminalResize(from: sessionWork, reduceMotion: false))
        #expect(sessionWork.defersTerminalResize(from: sessionBesidePrs, reduceMotion: false))
        #expect(sessionBesideTickets.defersTerminalResize(from: sessionBesidePrs, reduceMotion: false))
        #expect(sessionFocus.defersTerminalResize(from: sessionWork, reduceMotion: false))
        #expect(sessionWork.defersTerminalResize(from: sessionFocus, reduceMotion: false))

        // Reduce Motion never defers resize (instant swap).
        #expect(!sessionBesidePrs.defersTerminalResize(from: sessionWork, reduceMotion: true))
        #expect(!sessionFocus.defersTerminalResize(from: sessionWork, reduceMotion: true))
    }
}
