# Agents at work

**Use the existing session and chain models to show who needs attention, what they are doing and where to respond. V1 needs no new MCP tools, HTTP endpoints or aggregate event service.**

## Final candidates

Both designs show 96 sessions at Fit. Compare **Overview** first, then follow Frame v1 to Frame v2 and open Retry limit. These are editable static states with motion specifications. Use the Designs state picker to switch views.

- [Astra](/Users/juan/workdir/personal/juancode/designs/agents-at-work-final-astra.fig) follows curved sibling ribbons from each dispatcher. The handover view separates context succession from a task handoff. Owner questions open the existing Questions window. The native handoff proposes a flat SwiftUI canvas with fixed hit targets and subtle brightness changes.
- [Fable](/Users/juan/workdir/personal/juancode/designs/agents-at-work-final-fable.fig) groups related sessions into compact, named clusters. Neutral backgrounds leave color for session state. The owner question shows a draft with explicit Send, a V2 interaction. The separate terminal permission state routes to the terminal. Both keep the other request reachable.

## Infinite canvas

Choose a map layout and an agent style independently. Start with **Constellations + Chisels** for a quiet overview. Open the two files in Designs to compare the choices. The frames illustrate the proposed interactions with sample data.

[Canvas layouts](/Users/juan/workdir/personal/juancode/designs/agents-at-work-canvas.fig) shows 96 individual sessions across three root chains and one nested chain. Switch between **96 sessions** and **Focus and handover** for each layout.

| Layout | At a distance | On selection |
| --- | --- | --- |
| Constellations | Space separates work clusters. Nested brackets keep PR watch inside Relay recovery. | Curved paths reveal the immediate relationships. |
| Branch spines | Shared lines trace groups of dispatches. | Follow right-angle branches from the orchestrator to the selected session. |
| Ribbons | Parallel bands show membership and direction. | The selected path crosses bands to show where work moved. |

For a closer look at delegation, open **Workspace canvas / 96 sessions**. Solid arrows bundle recorded dispatch links. Each ribbon groups siblings in dispatch order, with positions held stable after placement. Slope and length carry no priority or progress information.

Switch to **Workspace canvas / Assistant open** to see the right panel scoped to Relay recovery. The canvas keeps its scale and positions, so some sessions fall outside the narrower viewport. The minimap shows the visible area and an edge shortcut points to Runtime. Both owner requests remain in the left sidebar. The Assistant links to the existing question window for the retry decision.

Follow Relay lead to session 14. It dispatches sessions 15–25 across two branches within Relay recovery. PR watch is a separate nested chain with its own orchestrator, session 37. Expand descendants in place and pan to see more. If distant descendants collapse, keep their requests visible. Select a session to reveal handoffs and context links.

[Agent states](/Users/juan/workdir/personal/juancode/designs/agents-at-work-glyphs.fig) includes a direct comparison and three zoom studies. **Chisels** use solid silhouettes for distant recognition. **Signals** use thin strokes to leave more space around connections. **Hinges** use angular shapes and orientation. A numbered amber flag stays independent of process state. An exited session can still have an open question.

Pan across clusters and use the minimap to keep your bearings. Zoom toward a session to reveal its task, role and current evidence. Fit restores the overview. A request outside the viewport gets an edge indicator. Selecting it reveals the request without discarding the previous viewport. Keep context succession, task handoff and dispatch visually separate.

## Earlier explorations

Open [agents-at-work.fig](/Users/juan/workdir/personal/juancode/designs/agents-at-work.fig) in juancode’s Designs panel. The file lives in the main checkout. Use the screen picker to compare **A   Session field** and **B   Task board**. Both show the same 96 individual sessions in four chains at 1680 × 1060. The original six 1440 × 900 frames remain under **Agents at work** for reference. All data is illustrative.

## Compare the two walkthroughs

Use ← and → in Designs to step through **96 sessions**, **Session selected**, **Context handover** and **Answer request**. The viewer switches rendered frames. The actions below describe the intended app interactions.

- **A   Session field** gives each session a fixed place and short title. A cutout diamond identifies a working orchestrator. The cyan facets pulse with activity. Selecting a glyph updates the right inspector without moving the other 95 sessions. The two owner requests stay above the inspector. Move focus between neighbors with the arrow keys in the proposed app, or search by task.
- **B   Task board** gives each chain a column and every session a numbered row with its task, role and state. Read down a column to find an agent by assignment. Select a row to open the bottom tray. Choosing a handover highlights both rows and places the previous and current sessions side by side. The owner controls stay pinned at the top.
- **Compare the same decisions.** Select Frame v2 in Relay recovery, then inspect the context transition from session 08 to 09. Follow successor targets 09. Open transcript preserves access to 08. Separately, Retry plan sent a task handoff to Retry limit. Select the amber question on 10 to draft a reply while the terminal request on 43 remains reachable.
- **Density.** Keep one target per session. At smaller widths allow panning in A and horizontal column scrolling in B. Search reveals the matching target in place. Session numbers are short display aliases for this example. Route actions by stable ID. Keep the status label available on focus and to accessibility APIs, and freeze the pulse under Reduce Motion.

## Original six states

### Reading the field

Each chain groups sessions around a larger orchestrator glyph. A tinted inset names the nested chain and its parent. The default view shows the active handoff. Select an orchestrator to reveal its dispatch arrows. Positions stay fixed as activity changes. Look for amber rings to find requests, then follow the same title in the pinned Needs you rail.

| State | What to look for |
| --- | --- |
| Default | Relay recovery has five members. The planner sent a handoff to Reconnect, which needs a retry limit. The Sub-chain inset shows PR watch and its three members. The tester there needs a terminal decision. The queued launch below the field is separate from the eight sessions. |
| Agent selected | A blue outline marks the focused orchestrator. Its evidence, last tool, chain notes and terminal actions replace the lower rail. Both requests remain visible. |
| Needs you focused | The amber focus outline and highlighted row identify the same request. The recommended answer is a draft. Send answer is the explicit V2 action. V1 opens the existing question window. |
| 13-20 agents collapsed | Eight nodes stay visible. Transport groups six more sessions and Storage groups four. Each branch reports its own role mix, failures and waiting count. The 15 members of Relay recovery exclude the three in PR watch. |
| State legend | Eight glyphs pair shape with text. Route samples distinguish dispatch, handoff and PR links. A numbered amber ring counts requests on one session. |

**At larger scales.** The **96 agents and handovers** frame shows 48 sessions in Relay recovery, 24 in its PR watch sub-chain and 24 in Search. Each mark represents one session in a stable slot. Blue bar heights capture a pulse in motion and convey no quantity. Keep exception counts in text and expose each mark’s role, title and status on focus. Select a group to inspect members in place. Both requests remain pinned even when their branches are collapsed.

**Context handover.** Selecting Transport shows the previous Socket framing session and its working successor side by side. The double chevron requires a recorded successor link. Follow successor opens the new session. Keep the previous transcript available. The separate Retry policy handoff in the rail is a request between agents and still awaits acceptance.

**Motion.** Pulse the blue waveform of a busy session. Brighten the three starting dots in sequence. Expand one amber ring slowly while a request is open. Run a single violet pulse from sender to recipient on a newly sent handoff. Historical handoffs stay still. Keep selection outlines fixed and preserve every label, glyph and line pattern under Reduce Motion.

- **Entry and return.** Put Agents at work next to Chains in the native sidebar. Present it in the detail area, keeping the existing session pane alive underneath, like [ChainView.swift](../../../apps/native/Sources/JuancodeApp/ChainView.swift). Preserve the prior selection, camera and focused request across a terminal visit. Escape clears selection, then returns to the previous view. Opening the field never attaches a new terminal, changes grid ownership or marks every session read.
- **Chains.** One group per active root, named and tinted with its chain palette. A nested chain is a named inset with its own count. Expand in place or open its chain overview. Unchained agents share a neutral group. Keep known completed members in their group until collapsed. Exclude archived sessions from the default field. Keep a link to every eligible Needs you item even if its node is hidden. Empty field offers New session and Open chains.
- **Nodes.** Put the orchestrator near the center and place its children in stable slots around it. Use the role above the state and short task or latest tool. Show title, provider, model if known, project, role, last observed time and evidence in the inspector. Unknown roles use the session title. Two implementers get distinct short titles. A missing member is a hollow marker with its last known label. Never manufacture a dispatcher for a loose member.
- **Routes.** On selection, solid arrows show dispatch and a dotted line identifies an explicit PR watch. A dashed arrow carries a single pulse on a newly sent handoff. Pending unsent stays outlined, acknowledged gets a tick, closed fades into history. A double chevron marks a context successor. Click a route for source, destination, summary, delivery, state, evidence and linked issue. Delivery alone never means acceptance. Cross-chain links terminate in a named jump marker until focused.
- **Navigation.** Click a node to inspect, double-click or press Return to reveal its session. Screen opens the existing terminal. Transcript opens a read-only chat projection for that ID. A chain label opens its overview and notes. Selecting a PR opens its existing detail or URL. Pan on background, pinch to zoom, Fit to restore. Tab through alerts first, then chains and nodes. Offer the same navigation via native accessible buttons with role, title, state, action and age. Respect Reduce Motion and increased contrast. All states have text and a symbol.
- **Scale.** With 1–5 agents center the occupied area and give each a readable task label. At 6–12 reserve a separate label slot under each node, hiding historical routes. At 13–20 or when labels overlap, collapse distant branches to role counts plus waiting and failure counts. Expand the selected group and show only its incident routes. A single 20-agent chain gets the same branch grouping. Keep each alert reachable in one click from the rail. Reserve slots by stable ID until explicit Fit or structural changes. Never reorder for activity. At narrow widths use a pinned Needs you count and slide-over inspector. Project filters explain hidden destinations and offer Reveal.
- **Rendering.** Use SwiftUI Canvas for glyphs and routes, ordinary SwiftUI controls above for nodes, selection and the rail. Reuse [ChainGraphView.swift](../../../apps/native/Sources/JuancodeApp/ChainGraphView.swift) pan/zoom behavior and [ChainPalette.swift](../../../apps/native/Sources/JuancodeCore/ChainPalette.swift). Cache layout by membership and viewport. Coalesce activity repaints, animate only visible changes and stop animation and detail reads when hidden.

## State and action rules

Keep process state, work outcome and owner requests separate. A question can outlive a process. Keep its beacon even over an exited node while the shared panel still lists it. Apply the first supported primary state below, retaining secondary facts in the inspector.

| Display | Evidence | Visual cue |
| --- | --- | --- |
| Unavailable / on hold | Disconnected or missing data / explicitly dormant | Hollow outline with last sync / dimmed ring with an explicit On hold label |
| Failed | Rejected launch, refused or failed prompt, or known abnormal exit | Red cross and reason. A pre-spawn failure stays in the dispatch strip. Distinguish delivery from process failure. |
| Waiting for input | Linked open question or running session with waiting_input | Amber ? for question or ! for terminal, slow expanding ring |
| Stalled | Current daemon stall advisory, or idle owner of an open stalled handoff; a busy session is never Stalled | Violet pause bars. Label the latter “Handoff stalled”. Clear on renewed progress or close. |
| Working | Running and busy | Pulsing blue waveform |
| Starting | Confirmed launch or activation awaiting activity, including pending seed delivery | Three sequential teal dots. A queued request has no node yet. |
| Done | Explicit chain member done or confirmed successful task result | Green check. New busy activity takes precedence. |
| Idle | Running and idle | Gray dash |
| Exited / unknown | Other exit / no reliable observation | Hollow square / gray dot. A clean PTY exit alone cannot prove task success. |

**Current action.** Start with the assignment title and actual activity, plus the latest available tool name and age from a bounded recent read on selection. For live labels, consume transcript records for visible busy sessions, keyed by session and sequence. Show “Running Edit” only for a matching open call in a known live turn. Otherwise say “Last tool · Edit” or just “Working · reconnect policy”. Clear current calls on result, turn end, exit or loss of continuity. Never assume a replay is fresh. No generated summaries, terminal scraping, raw arguments, thinking, output or prompt excerpts on the field. A failed tool call can be recovered within a turn.

**Needs you.** Share the sidebar's entry builder and review routing. Keep one rail entry per source ID, using the panel's existing exclusions and order. Group multiple requests on one node under a numbered beacon. Keep approvals or Today items without a reliable session link in the global rail. Selecting either end focuses both, with no camera jumps on arrival. Show the full question, recommendation and blocker when available. Preserve unstructured questions as text. In v1 use the existing Questions window, approval sheet, terminal or Today action. Later let a choice or free text fill a draft. Require explicit Send, lock while pending, preserve drafts on refusal, and reconcile by ID if Telegram or another window answers first. Never retry an ambiguous send automatically. Terminal permissions stay in the terminal. Acknowledging an inbox alert cannot approve anything.

**Dispatch.** Open a sheet with project, task, provider, model, role and worktree choice. Default to a human launch with no parent. Offer an explicit originating session for chain inheritance, showing the destination and subscription behavior before sending. Never silently attribute a dispatch to the selected node. Submit once with an idempotency key, show conflicts, and reconcile the receipt by dispatch ID. Replace a queued token with a node only when a real session appears. A failed prompt can already have typed bytes. Offer inspection, never automatic resend.

## Inventory at 43de7b17

Paths below are relative to [native Sources](../../../apps/native/Sources), [Oracle src](../../../apps/oracle-mcp/src) or [daemon crates](../../../apps/juancoded/crates). The desktop connects to the daemon directly. Oracle uses the native relay on 127.0.0.1:4280, including /ws. Oracle HTTP routes below live on :4281.

| Surface | Available evidence and source |
| --- | --- |
| Chains and roles | Native `JuancodeWire/Chain.swift:24–80` has slug, ID, active state, parent, brief, epic and typed members with optional role and done. Oracle `chain-tools.ts:65–85,158–190` exposes `chain_list`, `chain_show`, `chain_note` and `chain_notes`. `chains.ts` joins live activity. `roles.ts` defines orchestrator, planner, implementer and tester. `index.ts:1121–1178` serves GET/POST `/api/chain-notes` including lookup by fromSessionId. Read headline and log on focus. |
| Edges | Native `JuancodeWire/ChainHandoff.swift:50–92,224–270` records owners including human, issue, summary, evidence, timestamps, state, delivery and computed standing. `JuancodeCore/ChainGraph.swift:1–78` and `JuancodeApp/AppModel.swift:6188` combine handoffs, parentSessionId, successorOf, nested chains and explicit watch links. Oracle `chain-ask.ts` represents a question as a human handoff. |
| Sessions and push | GET `/api/sessions` via Oracle `index.ts:938`. Native `JuancodeWire/Protocol.swift:18–155` separates running/exited from busy/idle/waiting_input and carries identity, usage and prompt delivery. `JuancodeWire/WireProtocol.swift:470–515` covers exit, activity, optional settled changes, sessionMeta and tracked PRs. `JuancodeClient/RustCoreChains.swift:23,208` subscribes to chains and handoffs. Oracle `native-events.ts` mirrors events over one socket. |
| Attention | Native `JuancodeApp/NeedsYouPanel.swift:24–48,170–191` combines assistant approvals, explicit questions, prose questions, waiting terminals and Today items. `JuancodeApp/AppModel.swift:6085–6169` filters and answers via closeHandoff or queueMessageConfirmed. Separate `JuancodeClient/RustCoreAttention.swift`, `JuancodeApp/AttentionInbox.swift` and Oracle `attention.ts` use subscribeAttention replacement snapshots with acknowledged/resolved flags. Do not add the two counts. |
| Screens and transcripts | Daemon `juancoded-server/src/reads.rs:19–61` and Oracle `session-reads.ts` cover GET `/api/sessions/:id/{screen,scrollback,transcript,messages}` on the native API. Use screen with json=1 or subscribeScreen reset/row updates. Daemon `wire.rs:598–609` and `conn.rs:2122–2144` support subscribeTranscript replay and live records. Native `JuancodeWire/ChatTranscript.swift` folds messages. Oracle `index.ts:312,339,691,736` offers oracle_session_transcript, oracle_session_screen and historical oracle_session_search/excerpt. |
| Dispatch | Oracle `index.ts:1179–1240,1395–1410` exposes POST `/api/dispatch`, GET `/api/dispatches?limit=50` and GET `/api/dispatches/:id/wait`. `dispatch-status.ts` joins registry, durable result and current session. A queued request can already have started. `dispatch.ts:304–332` gates inheritance on chainInherit. POST `/api/queue` queues input to an existing session. |
| PRs | Native `JuancodeWire/TrackedPr.swift:96–125` has stable key, URL, watcher sessionId, checks snapshot, notifications and last poll. subscribeTrackedPrs yields trackedPrs snapshots. Show age and unavailable checks explicitly. |
| Stall and progress | Daemon `juancoded-server/src/wire.rs:1827–1834` pushes unsolicited stuck events. `juancoded-state/src/stuck.rs:173–207` distinguishes stall, repeated calls and undelivered input. Oracle `stall-watchdog.ts` separately watches subscribed dispatches for 20 minutes without transcript growth. Native `JuancodeCore/ProgramStatus.swift` carries optional untrusted program progress. |
| Usage | Native `JuancodeWire/Protocol.swift:40–93` has optional session usage, token categories, context and estimated costUsd. Oracle `index.ts:994` GET `/api/chain/tokens?sessionId=…` includes descendants. Never sum overlapping subtrees or treat missing cost as zero. |

## Gaps and minimum integration

- **One desktop projection, several clocks.** The socket already pushes core changes. Assistant approvals, notes and dispatch history have separate lifecycles. Observe AppModel and OracleModel, refresh notes on focus and recent dispatches on open, send and bounded visible-only refresh. Label limited history “Recent” when completeness is unknown. No global ordering guarantee. On reconnect replace snapshots, clear transient advisories, ignore old responses and disable stale actions until their source refreshes. A sidecar outage leaves core sessions usable. Show unavailable counts instead of “All clear”.
- **Swift client work.** The Rust transcript and stuck frames need native decoding and subscription handling for this surface. Start with GET messages?limit=12 as in `JuancodeClient/RustCoreChanges.swift:108`. Later cap concurrent transcript streams to focused and visible busy nodes, drop duplicates and unsubscribe on hide. Measure replay cost at 20 nodes before considering any compact server summary. Never open 20 screen streams. Missing provider records mean activity only.
- **Partial facts.** Parentage already exists where recorded. Leave older rows unlinked. No reliable universal percent complete, ETA, exact cost, durable current stall snapshot or semantic task description exists across providers. Show “2 members done · 1 open handoff” and optional timestamped estimates in detail. Program-reported progress belongs only to that program. No new endpoint is justified for v1.

## Proposed Beads work

Proposals only, each scoped to one session. Dependency names indicate required predecessors.

| Phase and proposed title | Depends on | Acceptance criteria |
| --- | --- | --- |
| V1 · Project chain and session state | — | Join stable IDs using existing graph links. Check missing parents, dormant owners, reassignment, stale reconnect and idle versus done with fixtures. |
| V1 · Share Needs you entries and destinations | — | Sidebar and field can consume one ordered projection. Verify question, prose, approval, terminal and Today routing without duplicate sends. |
| V1 · Ship the native field and jump loop | Both V1 projections | Sidebar entry, stable chain groups, role and state labels, handoff routes, alert rail and terminal return work with 1, 7 and 20 agents. Inspect recent tool via bounded read. Verify keyboard access and reduced motion manually. |
| V2 · Surface daemon stall advisories | State projection | Distinguish stall, repeat and delivery failure. Clear transient flags on progress and reconnect. Older peers still work. |
| V2 · Add live tool labels and transcript inspector | Native field | Replayed or completed calls never look live. No raw arguments on the field. Confirm subscriptions stop on hide and profile a 20-session fixture. |
| V2 · Answer questions in place | Native field | Explicit submit uses existing answer paths. Exercise refusal and simultaneous remote answer. Approval and terminal review still use native surfaces. |
| V3 · Show watched PRs | Native field | Only explicit watches draw lines. Stale checks show age. Opening a watch reaches the right PR across repositories. |
| V3 · Dispatch and reconcile recent launches | Native field | Confirm origin and provider, handle conflict and offline queue, replace receipt once on late start, never resend uncertain input. |

## Fable Pebbles v2: design reference

Design: [`designs/pebbles-v2-fable.fig`](../../../designs/pebbles-v2-fable.fig). Read-only: never edit it. Each frame is 1600 × 1000 and named `Fable Pebbles v2 / <state>`. The constants below are read off the `Phi rule` frame; use them instead of measuring.

### Frames (18)

1. Overview
2. Dispatch and handoff
3. Inspect terminal
4. Solo session
5. PRs open
6. Designs open
7. Exit before
8. Exit after
9. Exit history
10. Phi rule
11. States and motion
12. Chains in sidebar
13. Lead handover
14. Assistant open
15. PR review
16. Session work width
17. Session focus
18. Inspect transcript

### The φ rule (φ = 1.618)

One placement rule at three scales: every child takes the next golden angle around whoever dispatched it. Every size is 42 × a power of φ (half steps are √φ); the ladder is 16 · 26 · 42 · 53 · 68 · 110.

| Constant | Value |
| --- | --- |
| Pebble diameter `d` | 42 |
| Dispatcher | 53 (`d × √φ`) |
| Settled shell | 26 (`d / φ`) |
| Rim | 16 (`d / φ²`) |
| Gap between sibling hollows | 26 (`d / φ`); a group's ground reaches 16 past its hollows (`d / φ²`) |
| Gap between chains | 68 (`d × φ`); a chain's ground reaches 42 past its hollows (`d`) |
| Seat radius for seat `k` (1-based) | `0.85 × d × sqrt(k + φ)` (seat 1 = 58, seat 8 = 111) |
| Golden angle | 137.5° (seat `k` is at `k × 137.5°`; the 1st child of a dispatcher sits at 0°) |
| Hollow sizes → radius | 5 → 129, 8 → 148, 13 → 174, 21 → 207 |
| Panel split (map \| side panel) | 843 \| 521 (φ : 1); the map keeps its zoom and position, only its width changes |

Placement depends only on dispatch order: child 3 never changes where 1 and 2 sit, and adding or removing a session moves nobody. Zoom steps by √φ: 62 · 79 · 100 · 127 · 162 %.
