import Testing
@testable import JuancodeApp

/// The map session panel's keys, widths and terminal drops (juancode-l4im.20).
@MainActor @Suite struct AgentMapPanelExtrasTests {
    /// Only the keys the design names; anything else stays the terminal's.
    @Test func panelKeysAreOnlyTheNamedCommandChords() {
        func key(_ k: String?, up: Bool = false, cmd: Bool = true, other: Bool = false) -> AgentMapPanelKey? {
            AgentMapPanelKey(command: cmd, otherModifiers: other, key: k, upArrow: up)
        }
        #expect(key("[") == .previousSibling)
        #expect(key("]") == .nextSibling)
        #expect(key("\\") == .cycleWidth)
        #expect(key(nil, up: true) == .dispatcher)
        #expect(key("[", cmd: false) == nil)
        #expect(key("]", other: true) == nil)  // ⌃⌘] is the chain-tab shortcut
        #expect(key("k") == nil)
        #expect(AgentMapPanelWidth.work.next == .focus && AgentMapPanelWidth.focus.next == .work)
    }

    /// The divider (juancode-l4im.37): near Work or Focus it snaps; elsewhere it keeps
    /// the width as Work, never below a usable terminal nor leaving less than a map strip.
    @Test func dividerSnapsNearWidthsAndKeepsAnyOther() {
        let total = 1364.0  // Work 843 | 521
        #expect(AgentMapPanelWidth.settle(830, in: total) == (.work, nil))
        #expect(AgentMapPanelWidth.settle(1350, in: total) == (.focus, nil))
        #expect(AgentMapPanelWidth.settle(700, in: total) == (.work, 700))
        #expect(AgentMapPanelWidth.settle(1200, in: total) == (.focus, nil))  // map would be under the strip
        #expect(AgentMapPanelWidth.settle(300, in: total) == (.work, AgentMapPanelWidth.minFree))
        #expect(AgentMapPanelWidth.work.width(in: total, free: 700) == 700)
        #expect(AgentMapPanelWidth.work.width(in: 900, free: 800) == 900 - AgentMapPanelWidth.mapStrip)
        #expect(AgentMapPanelWidth.focus.width(in: total, free: 700) == total)
    }

    /// PRs or Tickets beside the session panel (juancode-l4im.61): the session panel sizes in
    /// what the side panel leaves, and takes all of it rather than leave a sliver of map.
    @Test func sessionPanelBesideASidePanel() {
        let side = AgentMapPanelWidth.peekWidth
        #expect(AgentMapPanelWidth.work.width(in: 1364, free: 0, beside: side) == 521)  // map 322
        #expect(AgentMapPanelWidth.work.width(in: 1100, free: 0, beside: side) == 579)  // map collapsed
        #expect(AgentMapPanelWidth.work.width(in: 1364, free: 700, beside: side) == 843 - AgentMapPanelWidth.mapStrip)
        #expect(AgentMapPanelWidth.focus.width(in: 1364, free: 0, beside: side) == 843)
        #expect(AgentMapPanelWidth.work.width(in: 400, free: 0, beside: side) == 0)
    }

    /// Resizable PRs panel width clamping: alone (down to minPrsWidth, up to total) and beside
    /// a session panel (leaving minFree for the terminal so tw + sw <= total).
    @Test func prsPanelWidthClampingAloneAndBesideSession() {
        let minPrs = AgentMapPanelWidth.minPrsWidth
        let minSession = AgentMapPanelWidth.minFree

        // Alone: [minPrsWidth, total]
        #expect(AgentMapPanelWidth.prsWidthBounds(in: 1364, besideSession: false) == minPrs...1364)
        #expect(AgentMapPanelWidth.prsWidth(200, in: 1364, besideSession: false) == minPrs)
        #expect(AgentMapPanelWidth.prsWidth(360, in: 1364, besideSession: false) == 360)
        #expect(AgentMapPanelWidth.prsWidth(720, in: 1364, besideSession: false) == 720)
        #expect(AgentMapPanelWidth.prsWidth(2000, in: 1364, besideSession: false) == 1364)
        #expect(AgentMapPanelWidth.prsWidth(0, in: 1364, besideSession: false) == AgentMapPanelWidth.peekWidth)
        #expect(AgentMapPanelWidth.prsWidth(.nan, in: 1364, besideSession: false) == AgentMapPanelWidth.peekWidth)

        // Beside a session panel: leaves minFree for the session panel
        let besideBounds = AgentMapPanelWidth.prsWidthBounds(in: 1364, besideSession: true)
        #expect(besideBounds == minPrs...(1364 - minSession))
        #expect(AgentMapPanelWidth.prsWidth(200, in: 1364, besideSession: true) == minPrs)
        #expect(AgentMapPanelWidth.prsWidth(640, in: 1364, besideSession: true) == 640)
        let clampedMax = AgentMapPanelWidth.prsWidth(1200, in: 1364, besideSession: true)
        #expect(clampedMax == 1364 - minSession)
        let sessionAtMax = AgentMapPanelWidth.work.width(in: 1364, free: 0, beside: clampedMax)
        #expect(sessionAtMax >= minSession)
        #expect(clampedMax + sessionAtMax <= 1364)

        // Narrow windows: never exceeds total and keeps tw + sw <= total
        for total in [900.0, 700.0, 400.0, 250.0, 0.0] {
            for preferred in [0.0, 200.0, 320.0, 521.0, 900.0] {
                let tw = AgentMapPanelWidth.prsWidth(preferred, in: total, besideSession: true)
                let sw = AgentMapPanelWidth.work.width(in: total, free: 600, beside: tw)
                let swFocus = AgentMapPanelWidth.focus.width(in: total, free: 0, beside: tw)
                #expect(tw >= 0 && tw <= total)
                #expect(tw + sw <= total)
                #expect(tw + swFocus <= total)
            }
        }
    }

    /// A file dropped on any terminal types the same text: quoted paths and a space.
    @Test func dropTypesQuotedPaths() {
        #expect(terminalDropText(["/tmp/a.png", "/tmp/my shot.png"]) == "/tmp/a.png '/tmp/my shot.png' ")
    }

    /// Top-bar project filter lists All projects, every project with its pebble count, and any
    /// remembered missing project with count 0 whose selection clears the filter.
    @Test func projectFilterMenuListsProjectsAndRememberedZeroCount() {
        let counts = [(project: "/w/juancode", count: 3), (project: "/w/relay-kit", count: 1)]
        let all = agentMapProjectFilterItems(counts: counts, picked: nil)
        #expect(all.map(\.menuLabel) == ["All projects", "juancode (3)", "relay-kit (1)"])
        #expect(all.map(\.selected) == [true, false, false])
        #expect(all.map(\.targetProject) == [nil, "/w/juancode", "/w/relay-kit"])

        let active = agentMapProjectFilterItems(counts: counts, picked: "/w/juancode")
        #expect(active.map(\.selected) == [false, true, false])
        #expect(active[1].targetProject == "/w/juancode")

        let stale = agentMapProjectFilterItems(counts: counts, picked: "/w/archived-repo")
        #expect(stale.map(\.menuLabel) == ["All projects", "juancode (3)", "relay-kit (1)", "archived-repo (0)"])
        #expect(stale.map(\.selected) == [false, false, false, true])
        #expect(stale.last?.count == 0)
        #expect(stale.last?.targetProject == nil)
    }
}
