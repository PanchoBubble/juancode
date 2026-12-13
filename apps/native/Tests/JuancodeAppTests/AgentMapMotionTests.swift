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
        let failed = scene(AgentMap(chains: [], unchained: [pebble("a", .failed)], links: []))
        let end = motion.update(failed.pebbles, now: t0, animate: true)
        #expect(end == t0.addingTimeInterval(0.18))
        #expect(motion.update(failed.pebbles, now: t0.addingTimeInterval(0.2), animate: true) == nil)

        let still = PebbleMotion()
        still.update(starting.pebbles, now: t0, animate: false)
        #expect(still.update(failed.pebbles, now: t0, animate: false) == nil)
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
}
