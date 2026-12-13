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

    /// Seat shifts smoothly interpolate world positions (including mid-move interruption),
    /// newly dispatched pebbles ease out from their dispatcher centre, and Reduce Motion swaps instantly.
    @Test func pebblePositionInterpolationAndSpawnFromDispatcher() {
        let motion = PebbleMotion()
        let t0 = Date(timeIntervalSince1970: 500)
        let lead = AgentMapScene.Pebble(session: pebble("lead", .working), center: CGPoint(x: 100, y: 50), diameter: 53)
        let w1Before = AgentMapScene.Pebble(session: pebble("w1", .working), center: CGPoint(x: 180, y: 50), diameter: 42, parentId: "lead")

        // First frame remembers positions without animating.
        #expect(motion.update([lead, w1Before], now: t0, animate: true) == nil)
        #expect(motion.moves.isEmpty)

        // Seat shift on w1 + newly dispatched w2 spawning from lead's centre.
        let w1After = AgentMapScene.Pebble(session: pebble("w1", .working), center: CGPoint(x: 260, y: 130), diameter: 42, parentId: "lead")
        let w2Spawn = AgentMapScene.Pebble(session: pebble("w2", .starting), center: CGPoint(x: 40, y: 140), diameter: 42, parentId: "lead")
        let end = motion.update([lead, w1After, w2Spawn], now: t0, animate: true)
        #expect(end == t0.addingTimeInterval(PebbleMotion.Move.duration))
        #expect(motion.moves["w1"]?.from == CGPoint(x: 180, y: 50))
        #expect(motion.moves["w2"]?.from == CGPoint(x: 100, y: 50))

        // Mid-move interpolation moves monotonically toward target and lands cleanly.
        let tHalf = t0.addingTimeInterval(PebbleMotion.Move.duration / 2)
        let w2Mid = motion.moves["w2"]!.position(at: tHalf, to: w2Spawn.center)
        #expect(w2Mid.x < lead.center.x && w2Mid.x > w2Spawn.center.x)
        #expect(w2Mid.y > lead.center.y && w2Mid.y < w2Spawn.center.y)
        #expect(motion.moves["w2"]!.position(at: t0.addingTimeInterval(PebbleMotion.Move.duration), to: w2Spawn.center) == w2Spawn.center)

        // Interrupting w1 mid-move chains from its interpolated position, never snapping back.
        let w1Mid = motion.moves["w1"]!.position(at: tHalf, to: w1After.center)
        let w1Rebased = AgentMapScene.Pebble(session: pebble("w1", .working), center: CGPoint(x: 320, y: 160), diameter: 42, parentId: "lead")
        motion.update([lead, w1Rebased, w2Spawn], now: tHalf, animate: true)
        #expect(motion.moves["w1"]?.from == w1Mid)

        // After the move finishes, timeline wakes return nil.
        let tDone = tHalf.addingTimeInterval(PebbleMotion.Move.duration + 0.05)
        #expect(motion.update([lead, w1Rebased, w2Spawn], now: tDone, animate: true) == nil)
        #expect(motion.moves.isEmpty)

        // Reduce Motion records no moves.
        let still = PebbleMotion()
        still.update([lead, w1Before], now: t0, animate: false)
        #expect(still.update([lead, w1After, w2Spawn], now: t0, animate: false) == nil)
        #expect(still.moves.isEmpty)
    }

    /// Below the identity zoom the drawn centres differ from the world seats; a move keeps its
    /// world offset on them, so it lands on the compacted seat instead of snapping (juancode-9xzp).
    @Test func movesCarryTheirWorldOffsetOntoCompactedCentres() {
        let motion = PebbleMotion()
        let t0 = Date(timeIntervalSince1970: 500)
        let before = AgentMapScene.Pebble(session: pebble("w1", .working), center: CGPoint(x: 180, y: 50), diameter: 42)
        let after = AgentMapScene.Pebble(session: pebble("w1", .working), center: CGPoint(x: 260, y: 130), diameter: 42)
        motion.update([before], now: t0, animate: true)
        motion.update([after], now: t0, animate: true)

        let drawn = AgentMapScene.Pebble(session: pebble("w1", .working), center: CGPoint(x: 70, y: 20), diameter: 42)
        let carried = motion.moves(carriedOnto: [drawn], from: [after])["w1"]!
        #expect(carried.from == CGPoint(x: -10, y: -60))
        #expect(carried.position(at: t0, to: drawn.center) == carried.from)
        let tHalf = t0.addingTimeInterval(PebbleMotion.Move.duration / 2)
        let world = motion.moves["w1"]!.position(at: tHalf, to: after.center)
        let mid = carried.position(at: tHalf, to: drawn.center)
        #expect(abs((mid.x - drawn.center.x) - (world.x - after.center.x)) < 1e-9)
        #expect(carried.position(at: t0.addingTimeInterval(PebbleMotion.Move.duration), to: drawn.center) == drawn.center)
        #expect(motion.moves(carriedOnto: [], from: [after]).isEmpty)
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
        #expect(AgentMapPanelMotion.gateDurationMs > AgentMapPanelMotion.settleDelayMs)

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
