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

        // Compact inbox and saved-output drawers animate via panelMotion without deferring terminal resize.
        let sessionWithInbox = AgentMapPanelMotion(sessionOpen: true, tab: nil, panelWidth: .work, compactInboxOpen: true)
        let sessionWithSaved = AgentMapPanelMotion(sessionOpen: true, tab: nil, panelWidth: .work, savedOutputOpen: true)
        #expect(sessionWithInbox != sessionWork)
        #expect(sessionWithSaved != sessionWork)
        #expect(!sessionWithInbox.defersTerminalResize(from: sessionWork, reduceMotion: false))
        #expect(!sessionWithSaved.defersTerminalResize(from: sessionWork, reduceMotion: false))

        // Workspace overlay motion respects Reduce Motion.
        #expect(WorkspaceOverlayMotion.animation(reduceMotion: false) != nil)
        #expect(WorkspaceOverlayMotion.animation(reduceMotion: true) == nil)
    }

    /// Narrowed SessionPanelKey stays equal when unrelated sessions, children, or siblings
    /// stream activity ticks, and changes when the selected session's own state or sibling list changes.
    @Test func sessionPanelKeyIgnoresUnrelatedChildAndSiblingActivity() {
        func makeMap(leadState: MapState, childState: MapState, siblingState: MapState,
                     unrelatedState: MapState, includeSecondSibling: Bool = true) -> AgentMap {
            let child = MapSession(id: "child", seatKey: "child", title: "Child", role: nil,
                                   status: MapStatus(state: childState, processGone: false),
                                   predecessors: [], children: [], subchains: [])
            let lead = MapSession(id: "lead", seatKey: "lead", title: "Lead", role: "worker",
                                  status: MapStatus(state: leadState, processGone: false),
                                  predecessors: [], children: [child], subchains: [])
            let sibling = MapSession(id: "sib", seatKey: "sib", title: "Sibling", role: "worker",
                                     status: MapStatus(state: siblingState, processGone: false),
                                     predecessors: [], children: [], subchains: [])
            let parent = MapSession(id: "parent", seatKey: "parent", title: "Parent", role: "orchestrator",
                                    status: MapStatus(state: .idle, processGone: false),
                                    predecessors: [], children: includeSecondSibling ? [lead, sibling] : [lead], subchains: [])
            let unrelated = MapSession(id: "other", seatKey: "other", title: "Other", role: nil,
                                       status: MapStatus(state: unrelatedState, processGone: false),
                                       predecessors: [], children: [], subchains: [])
            return AgentMap(
                chains: [MapChain(slug: "c1", name: "Chain 1", project: "/work/a", roots: [parent], subchains: [])],
                unchained: [unrelated],
                links: []
            )
        }

        func key(in map: AgentMap) -> AgentMapView.SessionPanelKey {
            let nav = MapNavigation(map)
            let byId = Dictionary(map.sessions.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            return AgentMapView.SessionPanelKey.make(
                session: byId["lead"]!, nav: nav, shownById: byId,
                width: .work, tab: .terminal, deferResize: false
            )
        }

        let base = key(in: makeMap(leadState: .idle, childState: .idle, siblingState: .idle, unrelatedState: .idle))
        let noisy = key(in: makeMap(leadState: .idle, childState: .working, siblingState: .needsYou, unrelatedState: .working))
        #expect(base == noisy)

        let ownStatusChanged = key(in: makeMap(leadState: .working, childState: .idle, siblingState: .idle, unrelatedState: .idle))
        #expect(base != ownStatusChanged)

        let siblingRemoved = key(in: makeMap(leadState: .idle, childState: .idle, siblingState: .idle, unrelatedState: .idle,
                                             includeSecondSibling: false))
        #expect(base != siblingRemoved)
    }

    /// Narrowed RightPanelKey ignores unrelated session activity ticks across all four tabs
    /// and invalidates when each tab's scoped inputs actually change.
    @Test func rightPanelKeyIgnoresUnrelatedActivityAcrossAllTabs() {
        func makeMap(unrelatedState: MapState, watcherState: MapState = .idle,
                     watcherTitle: String = "Watcher", prKey: String = "pr-1",
                     predecessors: [String] = []) -> AgentMap {
            let watcher = MapSession(id: "w1", seatKey: "w1", title: watcherTitle, role: nil,
                                     status: MapStatus(state: watcherState, processGone: false),
                                     predecessors: predecessors, children: [], subchains: [])
            let unrelated = MapSession(id: "u1", seatKey: "u1", title: "Unrelated", role: nil,
                                       status: MapStatus(state: unrelatedState, processGone: false),
                                       predecessors: [], children: [], subchains: [])
            return AgentMap(
                chains: [MapChain(slug: "c1", name: "Chain 1", project: "/work/a", roots: [watcher], subchains: [])],
                unchained: [unrelated],
                links: [MapLink(from: "w1", to: "w1", kind: .prWatch(prKey: prKey, number: 1))]
            )
        }

        func makeKey(_ tab: MapPanelTab, map: AgentMap, briefOpen: Bool = false) -> AgentMapView.RightPanelKey {
            AgentMapView.RightPanelKey.make(
                tab: tab, map: map, nav: MapNavigation(map), selected: "w1",
                prScope: nil, selectedPr: nil, assistantScope: nil,
                designsAll: nil, designPin: nil, ticketScope: nil, pickedTicket: nil,
                briefOpen: briefOpen, projectFilter: nil
            )
        }

        let calm = makeMap(unrelatedState: .idle, watcherState: .idle)
        let streaming = makeMap(unrelatedState: .working, watcherState: .needsYou)

        for tab in [MapPanelTab.prs, .assistant, .designs, .tickets] {
            #expect(makeKey(tab, map: calm) == makeKey(tab, map: streaming))
        }
        #expect(makeKey(.assistant, map: calm, briefOpen: true) == makeKey(.assistant, map: streaming, briefOpen: true))

        // Scoped structural changes still invalidate the relevant tab.
        #expect(makeKey(.prs, map: calm) != makeKey(.prs, map: makeMap(unrelatedState: .idle, prKey: "pr-2")))
        #expect(makeKey(.assistant, map: calm) != makeKey(.assistant, map: makeMap(unrelatedState: .idle, watcherTitle: "Renamed")))
        #expect(makeKey(.designs, map: calm) != makeKey(.designs, map: makeMap(unrelatedState: .idle, watcherTitle: "Renamed")))
        #expect(makeKey(.tickets, map: calm) != makeKey(.tickets, map: makeMap(unrelatedState: .idle, predecessors: ["old-1"])))
    }
}
