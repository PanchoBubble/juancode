import Foundation
import Testing
@testable import JuancodeCore
import JuancodeWire
@testable import JuancodeApp

@MainActor @Suite struct AgentMapMotionTests {
    /// Working, needs you, starting and stalled loop while tucked handles animate;
    /// idle, done, exited and failed stay paused.
    @Test func pebbleMotionLoopsOnlyActiveStates() {
        let looping = Set(MapState.allCases.filter(PebbleMotion.loops))
        #expect(looping == [.working, .needsYou, .starting, .stalled])
    }

    /// PR watch links map directly from `AgentMap.links` without building any scene.
    @Test func prWatchersDerivedDirectlyFromMapLinks() {
        let map = AgentMap(chains: [], unchained: [], links: [
            MapLink(from: "s1", to: "s1", kind: .prWatch(prKey: "pr-42", number: 42)),
            MapLink(from: "s2", to: "s2", kind: .prWatch(prKey: "pr-42", number: 42)),
            MapLink(from: "s3", to: "s4", kind: .successor),
        ])
        #expect(AgentMapView.prWatchers(in: map) == ["pr-42": "s1"])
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
