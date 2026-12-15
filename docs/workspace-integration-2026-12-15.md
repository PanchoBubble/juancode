# Approved workspace integration verification

Integration for juancode-qhgh.12 (complete approved workspace), under juancode-qhgh
(approved workspace implementation), on 2026-12-15.

The shell keeps one output/decision rail and one mounted terminal host. Tickets use
the central workspace at desktop widths. Designs, Assistant and Oracle cover the
terminal without relinquishing its host or reserving its visible canvas space.
Compact tools and the ⌥⌘I inbox overlay the same host. A mounted map refits when
its zero-width canvas becomes visible again, rather than retaining an offscreen
selection camera. Feature headings no longer
repeat the workspace's tool navigation.

Assistant's daily brief opens over the map; Oracle remains a separate conversation
destination. Switching between them invalidates the cached panel content, updates
the sidebar selection, and does not toggle the destination closed. Escape closes
the brief through the owning shell. Standalone brief/conversation destinations
retain their existing inbox presentation.

Map, output and Spotlight ticket links open `WorkspaceTicketDetail(key:)` with the
original project and exact ticket ID. The default ticket lane scope comes from the
selected chain's orchestrator cwd and epic. Explicit All remains All. Missing or
conflicting owner projects use the legacy epic resolver, which refuses an epic ID
shared by multiple trackers.

## Reference and capture method

Canonical design: `/Users/juan/workdir/personal/juancode/designs/epic-map-astra-v2.fig`.
All 20 final Output inbox frames were exported read-only with Oracle `design_call`
(`export_image`, `ids`, scale 0.6), using that absolute path. Reference renders:
`/tmp/juancode-qhgh12-evidence/design/<frame suffix>.png`.

Native renders: `/tmp/juancode-qhgh12-evidence/isolated/`. These are AppKit-hosted,
current Swift builds, not illustrations. App/session snapshots and the disposable
Beads executable are explicit test fixtures; no fixture data was added to the app.
The terminal grid test spawns a real bounded PTY child and reads `stty size`.

The optional `WorkspaceIntegrationTests` capture harness requires both
`JUANCODE_INTEGRATION_SNAPSHOTS` and `JUANCODE_CAPTURE_PROJECT`, and refuses the live
4281 port. Its disposable HTTP server registers the actual design routes, permits
GET only, restricts document paths to the copied project, and has both a maximum
lifetime and an EXIT/INT/TERM cleanup trap. The copied approved document and the
canonical document have the same SHA-256:
`92ef5c486027c5eb26c7679d9e0c21bd2b73d5d8b17608892deeaf0da0131734`.
No design edits or live application/sidecar restart were performed. The final
regression captures use port 9 and a disabled Beads executable, independently of
owner records. The full-shell capture intentionally shows queue unavailable when
its isolated endpoint does not provide the exhaustive dispatch contract.

## Per-state evidence

Frame IDs below have prefix `842838469:`. Native filenames are relative to the
isolated render directory above. Records differ from the illustrative design;
empty destinations are rendered as empty rather than populated with invented work.

| Approved state        | Frame | Native evidence                                                                                     | Behavior checked                                                                                            |
| --------------------- | ----- | --------------------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------- |
| Map                   | 25285 | `workspace-shell.png`, `dense-overview.png`, `dense-small.png`                                      | Project/sidebar/map hierarchy, real model input, compact geometry                                           |
| Terminal              | 25289 | `map-focus-terminal.png`, `compact-terminal.png`                                                    | Explicit selection opens the existing host; no kill or spawn                                                |
| Entry                 | 25293 | `entry.png`                                                                                         | Native launcher and retained quick-input draft; keyboard entry tests                                        |
| Project match         | 33778 | `project-match.png`                                                                                 | Project query and original directory selection                                                              |
| ⌘K Designs            | 34426 | `palette-designs.png`                                                                               | Actual native text editing filters the palette; Escape restores prior responder                             |
| ⌘K Tickets            | 34858 | `palette-tickets.png`                                                                               | Native search and project-qualified ticket destination                                                      |
| Child tasks           | 35533 | `dense-child.png`                                                                                   | Mounted branch drilldown and Back                                                                           |
| Nested branch         | 35967 | `dense-nested.png`                                                                                  | Nested branch path remains navigable                                                                        |
| Level 3               | 36692 | `dense-level-three.png`                                                                             | Actual Escape NSEvent returns one level                                                                     |
| Provider and worktree | 38547 | `provider-worktree.png`                                                                             | Exact provider/checkout/branch/base draft; receipt and surface-switch tests                                 |
| Ticket details        | 38990 | `ticket-details.png`                                                                                | Native detail loaded through disposable Beads CLI; original-project links                                   |
| Focus / Side terminal | 39431 | `live-pty-small.png`, `compact-keyboard-inbox.png`                                                  | Real PTY grid, deferred resize, host identity, ⌥⌘I                                                          |
| Designs               | 40190 | `designs.png`, `desktop-designs.png`                                                                | Actual copied .fig served through design routes; mounted terminal retained                                  |
| PRs                   | 40625 | `prs.png`, `desktop-prs.png`                                                                        | Visible row order and actual Arrow/R/G/Return events use existing actions                                   |
| Tickets               | 41060 | `tickets.png`, `desktop-tickets.png`                                                                | Central lanes, inbox coexistence, exact original-project epic scope, All retained                           |
| Assistant             | 41495 | `desktop-brief.png`, `assistant-brief.png`                                                          | Brief overlay, date/project feed boundaries, Escape, one shell inbox                                        |
| Oracle                | 41930 | `desktop-assistant.png`, `oracle-conversation.png`, `oracle-assigned.png`, `oracle-past-scoped.png` | Read-only saved chat browsing, per-chat drafts, assigned/past/project separation                            |
| Design comments       | 44794 | `design-comments.png`                                                                               | Copied document's real empty-thread response; stored draft/pin and cross-frame contracts tested             |
| Reply                 | 45327 | `reply-options.png`, `reply-unconfirmed.png`                                                        | Exact question/source linking; uncertain receipt cannot replay an answer                                    |
| Reply sent            | 45768 | `reply-recorded.png`                                                                                | Recorded answer persists and cannot be sent again; queue acceptance stays distinct from terminal submission |

The lifecycle regression keeps a pending human handoff across compact inbox,
PR/Tickets/Assistant/Oracle switches, desktop-to-compact resize and brief Escape.
It stages a retained output read, reopens the same rail and undoes it without an
acknowledgement. It compares actual `GhosttyHostView` identity throughout, rather
than only comparing a selected ID. The dense-map fixture explicitly clears the
persisted project filter so an unrelated previously selected project cannot hide
its test session.

## Validation

- `pnpm check`: passed, including lint, typecheck, 1,076 sidecar tests and 85 wire
  tests (existing skips: one sidecar, eight wire). The requested
  `~/.claude/bin/heavy` wrapper is absent; these gates ran directly.
- `swift build --package-path apps/native`: passed.
- Focused `swift test --package-path apps/native --filter ...`: 21 core checks in
  six suites and 37 app checks in ten suites passed; no full native suite and no
  `--skip-build`. Includes geometry/branch, ticket lanes, exhaustive queue,
  AssistantGroup, request/decision clients, output inbox, panel lifecycle and real
  terminal checks.
- Final camera/terminal/scope rerun: five checks in three suites passed, followed
  by a successful native build. The reviewed Oracle overlay render shows the map
  restored after its canvas was hidden.
- Separate isolated `WorkspaceIntegrationTests`: two checks passed, including the
  project-owner ambiguity regression and the current native capture sequence.
- Full logs, fixture server, bounded capture runner, GET request log, copied design
  and renders are retained under `/tmp/juancode-qhgh12-evidence/`.

## Integration APIs and deployment boundary

- `model.agentMap(.brief)` opens the daily brief over the map;
  `.assistant` toggles Oracle and `.showAssistant` opens it explicitly.
- `model.agentMap(.ticket(WorkspaceTicketKey(project:ticket:)))` presents a scoped
  ticket detail while preserving the map. Map and output links use the same native
  detail body without switching to the legacy board.
- `MapTicketScope.selection(chain:sessions:)` supplies the original-project epic
  default; explicit `.all` remains stored in the panel binding.
- Embedded `WorkspaceAssistantDestination(showsInbox:false, close:)` and
  `WorkspaceOracleView(..., showsInbox:false)` defer inbox ownership to the shell.
  Standalone callers keep the default shared inbox chrome.
- `WorkspaceOutputRail(openSession:)`, `SidebarDispatchQueue.shared.watch()` and
  `.rows(chain:model:)` remain the shared presentation/projection APIs.
- Exhaustive queues still require `GET /api/dispatches?scope=workspace` and response
  header `X-Juancode-Dispatch-Scope: workspace`. Older sidecars intentionally
  withdraw counts. Checkout forwarding and the workspace Assistant state in
  `OracleModel` remain present; request/receipt and Assistant tests passed together.

No outstanding implementation gaps were found in these checks. No follow-up
issues were filed. Updating the owner's running binary/sidecar is outside this
verification run; no live process was restarted.
