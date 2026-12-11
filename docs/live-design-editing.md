# Live design editing: watch an agent draw (spike, 2026-12-11)

Goal: the owner sees an agent's edits to `designs/*.fig` land on the frame as they happen,
sees which agent is editing what, and talks to that agent in one thread beside the design.

## Today (verified in code)

- The sidecar hosts `@open-pencil/core` 0.18 headless (`apps/oracle-mcp/src/design.ts`). One
  in-memory graph per file; every mutating `design_call` runs in the file's `serial` queue,
  saves the whole `.fig` atomically and clears the doc's PNG cache.
- The Designs panel polls `GET /api/designs` every ~2.5 s (`DesignsPanel.swift` `poll`) and,
  when a doc's `mtimeMs` moves, refetches its frames, comments and rendered PNGs
  (`/api/designs/frame.png`). The owner sees an edit 0-3 s late, a whole frame at a time,
  and not who made it beyond the doc's "Edited by" link.
- Comments: the owner draws regions, each is saved into the `.fig` at once, and one
  "Send N to <agent>" button sends every unsent one as a single message
  (`DesignCommentPrompt`). The agent replies/resolves with `reply_to_comment` /
  `resolve_comment`; the owner is pinged when their thread gets an answer.

## Measured (throwaway script on a copy of `designs/chains.fig`, 11 frames)

| Step                                      | Time                      |
| ----------------------------------------- | ------------------------- |
| First open (core import, fonts, parse)    | ~3.4 s (once per sidecar) |
| One `update_node` + whole-file save       | ~117 ms median (max 189)  |
| Re-render the touched 920x510 frame at 1x | ~93 ms median             |
| Same at 2x                                | ~350 ms median            |
| Sidecar RSS with core + one doc open      | ~580 MB                   |

So the lag the owner sees is the poll, not the render: an edit can be on screen ~250 ms
after the agent's call returns if the sidecar says which frame changed.

Core already reports exactly what changed: `SceneGraph.onNodeEvents({created, updated,
deleted, reparented, reordered})` fires per node during a tool call. Walking a node's
parents to its top-level frame (or Section child, as `listFrames` does) gives "this call
touched frame F" with no diffing.

## OpenPencil and pencil.dev

Two projects share the name; ours is `open-pencil/open-pencil` (npm `@open-pencil/*`, MIT;
`ZSeven-W/openpencil` and its `localhost:3100/mcp` are a different project).

- **OpenPencil app** (Vue 3 + CanvasKit WASM + Taffy, as a Tauri desktop app and a browser
  PWA; https://github.com/open-pencil/open-pencil). External agents (Claude Code, Codex, …)
  edit through **the running app's MCP server**: a stdio client finds it over a Unix socket
  (`mcp-<port>.sock`, fallback TCP 127.0.0.1:7600, token in an owner-only discovery file;
  `POST /rpc` / `POST /mcp`). The app must be open with the doc loaded. Edits are calls into
  the live editor, not file watching. Each tool call is one undo step, and agent undo never
  reverts the user's edits. **Each MCP session appears as an agent with a callsign whose
  cursor and outline sit on the layers each tool reads or changes**
  (https://openpencil-docs.pages.dev/programmable/mcp-server).
- **Collaboration**: Yjs CRDT over Trystero (peer-to-peer WebRTC, rooms by share link),
  with named cursors, shared selection and follow mode
  (https://openpencil-docs-elg.pages.dev/programmable/collaboration). That lives in the
  app, not in `@open-pencil/core` 0.18: core has no Yjs/CRDT code (checked in
  `node_modules`). Core does ship the browser `SkiaRenderer` and the graph events that
  drive its per-node invalidation (`editor/graph-events.ts`).
- **pencil.dev**: same shape. The desktop/IDE app runs an MCP server, Claude Code's
  commands land on the open canvas "immediately", and the frame fills in piece by piece as
  the agent's command stream arrives (https://docs.pencil.dev/ai-integration,
  https://betterstack.com/community/guides/ai/pencil-ai/). A `finish_working_on_nodes` tool
  ("clear working indicator") suggests a per-node "agent is working here" marker
  (unverified).
- **Elsewhere**: Figma's MCP `use_figma` runs Plugin API code inside the open file;
  cursor-talk-to-figma uses a WebSocket relay into a plugin; Webflow shows agent presence
  on the canvas.

Takeaway: everyone gets "watch it happen" by making the agent's tool calls apply to the
doc the viewer is showing, plus **agent presence on the touched layers**. We already have
the first half: agents and the Designs panel share one in-memory doc in the sidecar. What
is missing is a push from that doc to the viewer, and the presence outline. Neither needs
OpenPencil's app, its Yjs layer or a web canvas.

Driving the OpenPencil app instead (agents use its MCP, juancode embeds it) would give
true live canvas and presence for free. But the app must be running with the doc open,
it bypasses our headless doc and the comment regions/notifications built on it, and it
adds a second editor process. Not recommended now.

## Options

**(a) Push an event per edit, re-render just the touched frame (recommended first).**
Sidecar: subscribe to `onNodeEvents` around each mutating call, map node ids to top-level
frames, and publish `{path, mtimeMs, frames, sessionId, tool, summary, at}` on a new SSE
route `GET /api/designs/events` (the sidecar already streams SSE in `/api/chat/stream`).
The event also lists the touched layers'
frame-local bounds. App: one `URLSession.bytes` loop replaces the 2.5 s poll (the poll stays as a slow
fallback while the stream is down), refetches only the touched frame's PNG at 1x first,
and shows "<agent> is editing <frame>" on the row and canvas for a few seconds after the
last event, with an outline on the layers the last call touched (OpenPencil's agent
presence, drawn over our PNG). Cost: ~1-2 sessions, no new process, no new memory (renders the sidecar
already does). Limits: an edit appears as a whole-frame swap ~100-400 ms after each call,
not as a smooth animation; an agent that batches many changes in one `render` call shows
them all at once.

**(b) Embed a live CanvasKit canvas (WKWebView) fed an op stream.** Core ships the
browser `SkiaRenderer` with per-node invalidation driven by the same graph events, but no
sync layer: we would mirror the graph into the web view (send the `.fig` once, then
serialized node changes) and build pan/zoom and comment overlays again in web code, which
today are native SwiftUI. Cost: several sessions plus a second copy of core (~237 MB with
CanvasKit WASM) in a WebContent process, and two comment UIs or a port. Gain: changes
appear per node and could animate. Not worth it until (a) feels too coarse.

**(c) Render the touched frame's tiles only / diff PNGs.** Saves little: a 1x frame is
~100 ms already. Not pursued.

**Save cost.** Every edit writes the whole file (~117 ms incl. export). Fine for now; if
an agent issues dozens of calls a second, debounce saves per file (keep the event
immediate, write within ~500 ms) without changing what agents see.

## The owner's experience on top of (a)

1. **A design is visibly linked to the agent working on it.** The link exists
   (`docSessions`, set from `design_call fromSessionId`) but is wrong or missing too often:
   fixed by juancode-khpn.1 (comments go to the wrong agent; link only on mutating calls),
   juancode-khpn.4 (link survives a sidecar restart) and juancode-khpn.5 (agent caption on
   the doc row). New on top: the event stream carries the session id, so the row and the
   canvas show "editing now" live, and clicking it opens **watch mode**: the viewer follows
   the frame the agent last touched and shows the session's status line (busy / idle /
   needs you, from the session list the app already has). The owner can pin a frame to
   stop following.
2. **Comments as a chat thread beside the design.** Drafting several region notes and
   sending them as one message already works ("Send N"); juancode-khpn.6 makes the sent
   mark durable. New: one chronological thread per doc that interleaves the owner's notes
   (drafts marked as drafts until Send), the agent's replies, and "changed <frame>: <tool>
   on <layers>" entries from the event stream, so the conversation and the edits read
   together. The send prompt asks the agent to reply on each thread with what it changed.
   Drafts are already in the `.fig` before Send, so an agent reading `design_comments`
   could see them; the thread work marks unsent ones as drafts in that output.
3. **Jump between the thread and the session.** Design → session exists ("Open Session"
   in the row menu, "Sent to" link in the footer); the thread header gets it too. New:
   session → design, a chip on a session that is editing a doc ("Editing chains.fig ·
   Overview") that opens the Designs viewer in watch mode.

Smallest version that feels like "watch it happen": the event stream, the app consuming
it with the live "editing now" badge, and watch mode following the agent's frame. The
thread and the session chip come after.

## Coexistence of owner comments and agent edits

Both go through the same per-file `serial` queue, so they never interleave on the graph;
an owner comment added mid-edit lands between two agent calls and both are saved. The
event stream also carries comment changes (owner's or agent's), so the thread updates
without a poll. A comment's layer ids (`nodeIds`) can go stale if the agent deletes those
layers; the region stays, which is enough to read.

## Not doing now

- The WKWebView canvas (b): revisit if whole-frame swaps feel too coarse in use.
- Debounced saves: only if an agent's call rate makes saves the bottleneck.
- Multi-agent locking: two agents on one doc are already serialized; the indicator shows
  both.

## Tickets

Epic juancode-r9e3 (Live design editing), in order:

- juancode-r9e3.1: sidecar pushes a design-change event per edit (SSE `/api/designs/events`).
- juancode-r9e3.2: Designs panel consumes it, with live frame updates, an "agent is editing" badge and a layer outline.
- juancode-r9e3.3: watch mode that follows the agent's frame and shows its status. Needs juancode-khpn.1 (comments go to the wrong agent).
- juancode-r9e3.4: one chat thread per doc with notes, replies and change entries. Needs juancode-khpn.6 (durable sent mark).
- juancode-r9e3.5: jump between a design thread and the agent's session, both ways.

Already covered in juancode-khpn: juancode-khpn.1 (correct doc-to-agent link), juancode-khpn.4 (link survives a restart), juancode-khpn.5 (agent caption on the doc row), juancode-khpn.6 (durable sent mark).
