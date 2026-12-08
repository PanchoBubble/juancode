# Right panel: chains, PRs, tickets

Epic juancode-gxoe. Designed in OpenPencil, document "assistant", page 1, frame
"5 · Right panel: chains, PRs, tickets" (x 1600, y 2000, below frame 4). Export:

- `right-panel-states-A-G.jpg`: the panel in seven states (A–G), 340 px each.

Not approved yet. The owner reviews it before any implementation ticket exists.

## Where it comes from

The Assistant dock (`OracleDock.swift`) leaves the right side (epic juancode-i2hv). A
tabbed right rail already sits there: `RightRailPanels` (`RootView.swift:62-64, 203-211`,
`GitHubQueueRail.swift:10-44`), 220 px wide by default, with tabs for worktree,
Assistant, PRs, Tickets (Linear only) and Chains. **This design grows that rail.** It
adds no second surface. The Assistant tab goes, because the Assistant now lives in the
sidebar. Chains, PRs and Tickets stay as the three tabs. The data each tab needs exists
today:

- **Chains**: `Chain` with members (session, tracked PR, beads, Linear), member roles
  (orchestrator, planner, implementer, tester) and `done`. Questions are `chain_ask`
  handoffs to the human. Notes and the summary come from the chain-notes log. The colour
  is derived from the slug (`ChainPalette`).
- **PRs**: `ViewerPr` (mine or review requested, plus the daemon's attention rank) and
  `TrackedPr` (watching session, needs-decision state). Each PR carries checks, review
  decision, unresolved threads and stack position.
- **Tickets**: beads through the `bd` CLI (`list`, `ready`, `blocked`, detail with
  dependencies).

## Decisions

1. **Three tabs, one panel.** A segmented switch (Chains · PRs · Tickets) heads the
   panel. An orange count on a tab shows how many items in it need the owner. Chains and
   PRs get counts; Tickets never does. Next to the switch sit the follow toggle
   (crosshair) and collapse. Under them, a scope line reads "All projects", a project,
   or an epic.
2. **Chains tab (A).** One card per chain, ordered by what needs the owner: chains with
   a question or failing CI first, then running ones, then "N inactive · Show". The
   expanded card has:
   - the chain tag and name, and the epic chip;
   - a progress bar (done green, working dark green, waiting blue, not started grey)
     with a caption ("3 of 7 done · 2 working · 1 waiting on you");
   - a Plan › Build › Test strip built from member roles;
   - the open question, inline with its answers (Skip it / Fix first / Open);
   - the sessions, nested under the orchestrator chat with tree guides in the chain
     colour, using the same one-line 26 px rows as the sidebar;
   - a footer with its PR, its ticket counts and the time of the last note.

   Running chains collapse to one line with a mini bar. "Start loop…" stays at the
   bottom.
3. **Chain opened in place (B).** Clicking a chain title drills in; "‹ Chains" goes
   back. It shows the orchestrator's summary, progress, sessions by role, PRs, the
   epic's ticket counts ("Open in Tickets ›"), the notes log and a note field. "Graph"
   opens the existing chain overview (`ChainOverviewView`) in the main pane. The panel
   never draws the graph itself.
4. **PRs tab (C).** Filter chips: All / Mine / Review / Needs you. PRs are grouped by
   how much they need the owner:
   - **Decision needed** opens as a card: failing checks, the watching session, the
     agent's question and the actions.
   - **Review requested**.
   - **Mine · waiting**.
   - **Merged today**, folded.

   A row reads: state icon · #number title · stack position · CI (green check, red ✕,
   orange spinner, dashed for none) · threads · review (thumbs up approved, red diff
   for changes requested, eye for pending) · the watching session's provider icon.
5. **Tickets tab (D).** One epic at a time, picked in the scope line, with a beads |
   Linear source switch. Sections follow bd: In progress / Ready (no open blockers,
   "Work on it") / Blocked (names its blockers: "after .4 .5") / Done (folded).
   Selecting a ticket expands it:
   - what it waits on and what it unblocks;
   - the session working it, with reveal-in-sidebar;
   - the assistant chat that dispatched it.

   "Other epics" sits at the bottom with their counts.
6. **Follow selection (E).** With the crosshair on, the panel shows what the session
   selected in the sidebar belongs to, stacked: chain (role, siblings, the chat that
   dispatched it), ticket, PR, last note. With it off, the panel keeps its own tab and
   scope.
7. **Links back.** A session row selects that session in the sidebar and opens it in
   the main pane. A chain tag or the chat icon opens the assistant chat that started
   the chain. Hovering a row shows two buttons: reveal in sidebar, and open dispatching
   chat. A PR opens the PR detail; a ticket opens its detail.
8. **Empty states (F).** Each tab offers a next step:
   - No chains: Start loop / New chat.
   - Nothing needs you: Show all N.
   - Epic done: Close epic / Pick epic.
   - No beads: Use Linear.
9. **Collapsed (G).** A 36 px strip with the three tab icons. Counts stay on their
   badges, and a red dot replaces the count when a PR's CI fails. Clicking an icon
   opens the panel on that tab, and hovering shows the top item. ⌘⇧C / ⌘⇧P / ⌘⇧L open a
   tab (the existing shortcuts); ⌘⌥0 collapses or expands.

## Gaps in today's data the design relies on

- A chain stores no epic. The epic id is only passed at dispatch
  (`StartLoopSheet.swift:134`).
- A ticket has no session field. Its session is found through chain membership.
- A PR has a session only when it is tracked (`TrackedPr.sessionId`).
- PRs carry no mergeable/merge-state field, so approved + green is the nearest thing
  to "ready to merge".
- "Done" on a session member is the chain member's `done` flag, not the session's state.

## Questions for the owner

1. Grow `RightRailPanels` into this panel (recommended), or build a new view and
   delete the rail?
2. The rail's worktree tab: keep it as a fourth tab, move it elsewhere, or drop it?
3. Tickets: beads only, or beads and Linear behind the source switch, as drawn?
4. Store the epic on the chain (a new `Chain` field set by Start loop), so the chain
   card and the Tickets tab link both ways?
5. Follow selection: on or off by default?
6. Answering a chain question from the panel (A): is replying to the handoff enough,
   or should it also post a chain note?
7. Width: 340 px fixed, or keep the drag range (170–480) with 340 as the default?
8. ⌘⌥0 for collapse is new: fine, or another key?

The OpenPencil document "assistant" has never been saved to a file. The frame exists
only in the open app until someone saves it.
