import JuancodeCore
import JuancodeWire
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
        #expect(key("w") == .close)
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

    /// Top-bar project chip shows "All projects · N repos" when >1 repo is live, or the active
    /// repo and/or Started-from origin facet.
    @Test func projectChipTitleShowsRepoCountAndOriginFacet() {
        #expect(agentMapProjectChipTitle(project: nil, origin: nil, originTitle: nil, repoCount: 0) == "All projects")
        #expect(agentMapProjectChipTitle(project: nil, origin: nil, originTitle: nil, repoCount: 1) == "All projects")
        #expect(agentMapProjectChipTitle(project: nil, origin: nil, originTitle: nil, repoCount: 3) == "All projects · 3 repos")
        #expect(agentMapProjectChipTitle(project: "/w/juancode", origin: nil, originTitle: nil, repoCount: 3) == "juancode")
        #expect(agentMapProjectChipTitle(project: nil, origin: .byHand, originTitle: nil, repoCount: 2) == "By hand")
        #expect(agentMapProjectChipTitle(project: nil, origin: .assistant("o1"), originTitle: "Plan v3", repoCount: 2) == "From Plan v3")
        #expect(agentMapProjectChipTitle(project: "/w/juancode", origin: .byHand, originTitle: nil, repoCount: 2) == "juancode · By hand")
    }

    /// Map PRs panel sorting: `.needsYou` stays grouped; every other `PrSort` flat-sorts
    /// in-scope and FYI rows with `needsYou` pinned on top and `navigationOrder` matching display.
    @Test func mapPrSectionsSortAcrossAllPrSortCases() {
        func mapRow(_ n: Int, updated: String?, created: String?, threads: Int = 0,
                    checks: PrChecks = .passing, watcher: String? = "w1",
                    chains: [String] = ["alpha"], needsYou: Bool = false) -> MapPrRow {
            let pr = PullRequest(
                number: n, title: "PR \(n)", url: "https://github.com/o/r/pull/\(n)",
                branch: "b\(n)", draft: false, checks: checks, author: "me",
                unresolvedComments: threads, createdAt: created, updatedAt: updated
            )
            return MapPrRow(
                row: ViewerPr(pr: pr, repo: "o/r", reason: .mine),
                cwd: "/w/r", tracked: nil, watcher: watcher, watcherTitle: watcher,
                chains: chains, needsYou: needsYou
            )
        }

        let rows = [
            // In-scope ("alpha")
            mapRow(1, updated: "2026-12-01T10:00:00Z", created: "2026-11-01T00:00:00Z", threads: 2, checks: .passing),
            mapRow(2, updated: nil, created: "2026-11-20T00:00:00.500Z", threads: 0, checks: .pending),
            mapRow(3, updated: "2026-12-08T10:00:00Z", created: "2026-10-01T00:00:00Z", threads: 5, checks: .failing),
            mapRow(4, updated: "2026-11-30T10:00:00Z", created: nil, threads: 2, checks: .failing),
            mapRow(5, updated: "2026-12-07T10:00:00Z", created: "2026-11-25T00:00:00Z", threads: 9, checks: .none, needsYou: true),
            // Outside scope ("beta" / unwatched) -> FYI
            mapRow(6, updated: "2026-12-02T10:00:00Z", created: "2026-11-05T00:00:00Z", threads: 1, checks: .passing, watcher: nil, chains: []),
            mapRow(7, updated: "2026-12-09T10:00:00Z", created: "2026-10-15T00:00:00Z", threads: 4, checks: .failing, watcher: "w2", chains: ["beta"]),
            mapRow(8, updated: "2026-12-03T10:00:00Z", created: "2026-11-18T00:00:00Z", threads: 0, checks: .pending, watcher: "w3", chains: ["beta"], needsYou: true),
        ]

        // .needsYou: grouped, preserves queue order within each slice
        let grouped = MapPrSections(rows: rows, scope: .chain("alpha"), sort: .needsYou)
        #expect(grouped.grouped)
        #expect(grouped.inScopeCount == 5)
        #expect(grouped.needs.map(\.pr.number) == [5])
        #expect(grouped.waiting.map(\.pr.number) == [1, 2, 3, 4])
        #expect(grouped.fyi.map(\.pr.number) == [6, 7, 8])
        #expect(grouped.navigationOrder.map(\.pr.number) == [5, 1, 2, 3, 4, 6, 7, 8])

        // .recentlyUpdated: pinned needsYou first, newest updatedAt next, nil stamp last
        let updated = MapPrSections(rows: rows, scope: .chain("alpha"), sort: .recentlyUpdated)
        #expect(!updated.grouped)
        #expect(updated.needs.map(\.pr.number) == [5])
        #expect(updated.waiting.map(\.pr.number) == [3, 1, 4, 2])
        #expect(updated.fyi.map(\.pr.number) == [8, 7, 6])
        #expect(updated.navigationOrder.map(\.pr.number) == [5, 3, 1, 4, 2, 8, 7, 6])

        // .recentlyOpened: fractional ISO8601 parses, nil stamp last
        let opened = MapPrSections(rows: rows, scope: .chain("alpha"), sort: .recentlyOpened)
        #expect(opened.waiting.map(\.pr.number) == [2, 1, 3, 4])
        #expect(opened.fyi.map(\.pr.number) == [8, 6, 7])
        #expect(opened.navigationOrder.map(\.pr.number) == [5, 2, 1, 3, 4, 8, 6, 7])

        // .mostThreads: descending count, ties (#1 and #4 both 2) keep input order
        let threads = MapPrSections(rows: rows, scope: .chain("alpha"), sort: .mostThreads)
        #expect(threads.waiting.map(\.pr.number) == [3, 1, 4, 2])
        #expect(threads.fyi.map(\.pr.number) == [8, 7, 6])
        #expect(threads.navigationOrder.map(\.pr.number) == [5, 3, 1, 4, 2, 8, 7, 6])

        // .ciFailingFirst: failing (newest updated first) -> pending -> passing/none
        let ci = MapPrSections(rows: rows, scope: .chain("alpha"), sort: .ciFailingFirst)
        #expect(ci.waiting.map(\.pr.number) == [3, 4, 2, 1])
        #expect(ci.fyi.map(\.pr.number) == [8, 7, 6])
        #expect(ci.navigationOrder.map(\.pr.number) == [5, 3, 4, 2, 1, 8, 7, 6])

        // .all scope merges all rows into one flat list with both needsYou pinned in input order
        let allUpdated = MapPrSections(rows: rows, scope: .all, sort: .recentlyUpdated)
        #expect(allUpdated.needs.map(\.pr.number) == [5, 8])
        #expect(allUpdated.waiting.map(\.pr.number) == [7, 3, 6, 1, 4, 2])
        #expect(allUpdated.fyi.isEmpty)
        #expect(allUpdated.navigationOrder.map(\.pr.number) == [5, 8, 7, 3, 6, 1, 4, 2])
    }
}
