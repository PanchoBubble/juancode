# Live design editing: a design chat with the agent, edits landing live (spike, 2026-12-11)

Goal: inside the design view, the owner chats with the session working on that design.
Messages carry pins on exact spots, several pinned notes go to the agent as one turn, and
the agent's reply and its edits come back into the same chat while the edits land on the
canvas live. This doc designs the chat's data flow (the centrepiece) and the push-per-edit
live view under it.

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

## Centrepiece: a design chat with the working session

**Target (owner, 2026-12-11).** The design view has a chat with the session working on
that doc. Any message can carry pins or regions on exact spots of the design. Pin markers
stay on the canvas and link to their message: clicking either one highlights the other.
The owner composes several pinned notes plus free text as drafts and sends them **all at
once, as one turn**, to the working session. The session's reply and its edits come back
into the same chat, each edit linked to the pin it addressed. Pins show whether they are
draft, open or addressed. The live view below (push per edit) is the foundation: edits
land on the canvas as they happen, and the chat lists them as they arrive.

### What already exists and is reused

- **Pin = one core comment + one region entry.** `addFrameComment` (`design.ts`) adds a
  core comment on the frame at the region's top-left, and writes
  `{frameId, x, y, width, height, nodeIds}` to `<doc>.fig.regions.json` keyed by the
  comment id. That stays the durable, committed form of a pin, so OpenPencil still sees
  the threads and `design_comments` still gives agents the region and layer ids.
- **Batched send.** "Send N to <agent>" already sends every unsent comment in one
  message (`DesignCommentPrompt`, `JuancodeCore/DesignDocs.swift:161`) through
  `session.submit` (delivered/rejected outcome). The new turn format extends this prompt.
- **Replies and resolution.** These use `reply_to_comment` / `resolve_comment` on core
  comments, plus `ownerThreadNews`, which pings the owner when their thread is answered.

### New records

The **chat log** has one per doc and lives in the sidecar's state dir:
`~/.juancode/design-chat/<sha1 of abs path>.jsonl`. It is not in git. It holds session ids
and turn chatter, which do not belong in a committed side store (the same reasoning as
juancode-khpn.4). It has three entry kinds:

```text
owner  {id, turn, at, text, to: sessionId, state: draft|sending|delivered|failed,
        pins: [{key, frameId, region, nodeIds, text, commentId?}]}
agent  {id, turn, at, sessionId, text, pins: [{commentId, status: addressed|question, note?}]}
edit   {id, turn?, at, sessionId, frames, nodes, tool, summary, pins: [commentId]}
```

**Pin state** is derived from these records, not stored twice:

- `draft`: in an owner entry with `state: draft`; no core comment yet.
- `open`: the core comment exists and is unresolved.
- `addressed`: the agent marked it addressed, or the comment is resolved.
- `question`: the agent replied without resolving.
- Reopening a resolved comment (the existing update route) makes the pin `open` again, and
  the next turn carries it.

### Data flow

1. **Compose.** Each pin the owner drops goes into the current draft entry: a key, the
   frame, the region and the layers under it. Layers are computed by `layersIn` through a
   cheap `POST /api/designs/chat/draft`, so the draft survives a relaunch and shows on any
   client. Free text goes in the same entry. Drafts never touch the `.fig`, so agents
   cannot see half-written direction (today they can) and composing causes no saves.
2. **Send** (`POST /api/designs/chat/send {path, to, draftId}`). In one `serial` op on
   the doc, the sidecar:
   - creates a core comment plus a region entry per pin, saved once;
   - fills each pin's `commentId`;
   - assigns turn `T`;
   - sets the entry to `sending`;
   - returns the turn prompt.
3. **Deliver.** The app submits the prompt to the linked session's pty with the existing
   `session.submit` and reports the outcome (`POST /api/designs/chat/delivery {turn, ok,
reason}`).
   - A failure leaves the comments in place and shows "Not delivered · Retry". Retry
     re-submits the same prompt, so no pins are duplicated.
   - The recipient is the doc's linked session, chosen with the visible To: picker from
     juancode-khpn.1 (comments go to the wrong agent). There is never a silent fallback.
4. **Turn prompt.** It carries:
   - the turn id and the doc path;
   - each pin as `[P1] comment <id>, frame <name> (<id>), region …, layers …: <text>`;
   - the free text.

   It asks the agent to:
   - pass `fromSessionId` and `pins: ["<commentId>"]` on every `design_call` that
     addresses a pin;
   - finish with one `design_chat_reply {path, turn, text, pins: [{id, status, note?}]}`.

5. **Edits stream back.** `design_call` gains an optional `pins` argument. The per-edit
   event (below) carries it, and the sidecar appends or coalesces an `edit` entry linked to
   those pins: consecutive edits by one session within a turn become one entry listing the
   frames and layers. If the agent omits `pins`, the edit is linked to any pin whose
   `nodeIds` it touched and marked "likely".
6. **Reply.** `design_chat_reply` appends the `agent` entry. For each addressed pin it
   runs `reply_to_comment` (the note) and `resolve_comment` on the core comment in one
   save, so OpenPencil and `design_comments` stay true. It sends one owner ping per turn,
   replacing `ownerThreadNews`' ping per thread for chat turns, and publishes a `chat`
   event.
7. **Agent ignores the tool.** If the turn was delivered, the session goes idle, and no
   `design_chat_reply` arrived, the chat shows "<agent> answered in its session · Open
   session". This is a shortcut: we don't scrape the transcript.
8. **Owner follows up.** The next draft can quote a pin (reopening it) or add new ones, and
   it becomes turn `T+1`.

### In the UI (native, beside the frame)

- Messages are listed oldest first. Owner turns show numbered pin chips, the agent's
  reply shows per-pin status, and edit entries show a frame thumbnail link and the pins
  they address.
- Clicking a pin chip selects that pin on the canvas, and clicking a canvas pin scrolls
  to and highlights its message.
- Pin markers are styled draft (dashed), open (accent) and addressed (check, dimmed).
- The composer holds the drafts plus free text, and one Send names the recipient.
- The header shows the linked session with its live status and an "Open session" link.
  The session view gets a chip back to the doc.

### As built (juancode-r9e3.1, .2, .4, .6, .7)

Where the implementation differs from or adds to the plan above:

- **Events.** `GET /api/designs/events` sends `event: design` with `kind` `edit`, `comment`
  or `chat`. `frames: []` means the whole doc (an on-disk reload). A client that connects
  gets the last event per doc, nothing older. Code: `apps/oracle-mcp/src/design-events.ts`.
- **Chat log.** It is append-only JSONL: a changed entry is appended again with the same
  id, and the last copy wins. A per-doc lock serializes draft, send, delivery, reply and
  edit recording, so a double Send is one turn. `GET /api/designs/chat` returns the
  entries with each owner pin's derived `state`. Code: `apps/oracle-mcp/src/design-chat.ts`.
- **Follow-ups.** A draft pin with a `commentId` quotes a sent pin (`quote: true`). On
  Send it replies on that thread as the owner and reopens it, without making a new
  comment. Answering the agent's question works this way.
- **Edits.** An edit is attributed to the latest turn sent to its session, or else the
  latest turn. A doc with no sent turn gets no chat entries.
- **Replies.** `design_chat_reply` takes a pin's comment id or its `P<n>` from the prompt.
  A `question` pin gets the note as a reply and stays open.
- **App.** The poll drops to every 15 s while the stream is up. PNGs are versioned per
  frame, so an edit refetches only the frames it touched. A new frame URL waits 150 ms,
  so a burst of edits fetches only the last render; it does not fetch 1x first. The
  "agent answered in its session" note appears 10 s after a delivered turn with no reply
  while the session is not busy. A send that has had no delivery report for 20 s offers
  Retry. Threads made outside the chat still show as orange markers, with the reply and
  resolve popover.
- **Not built.** The pins filter in the chat header, watch mode (juancode-r9e3.3) and the
  chip from the session view back to the doc (juancode-r9e3.5).

## Foundation: the live view (push per edit)

### Measured (throwaway script on a copy of `designs/chains.fig`, 11 frames)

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

## Coexistence of owner comments and agent edits

Pins, replies and agent edits all go through the doc's `serial` queue, so they never
interleave on the graph. A pin's `nodeIds` can go stale if the agent deletes those layers.
The region stays, which is enough to read. Two agents on one doc are serialized, and the
chat names each edit's session.

## Not doing now

- The WKWebView canvas (b): revisit if whole-frame swaps feel too coarse in use.
  Revisited 2026-12-29: a prototype works, see `designs-live-canvas-evaluation.md`.
- Debounced saves: only if an agent's call rate makes saves the bottleneck.
- Multi-agent locking: two agents on one doc are already serialized; the indicator shows
  both.

## Tickets

Epic juancode-r9e3 (Live design editing). The live view comes first, then the chat:

- juancode-r9e3.1: the sidecar pushes a design-change event per edit (SSE `/api/designs/events`).
- juancode-r9e3.2: the Designs panel updates frames live, with an "agent is editing" badge and a layer outline.
- juancode-r9e3.4: the sidecar design chat store, draft pins and the batched Send API.
- juancode-r9e3.6: agent side: the turn prompt, `design_chat_reply` and pin-linked `design_call` edits.
- juancode-r9e3.7: the native design chat panel, with pins linked to messages and pin states.
- juancode-r9e3.3: watch mode, which follows the agent's frame and shows its status.
- juancode-r9e3.5: jumping between the design chat and the agent's session, both ways.

Smallest version that gives the full loop: .1, .2, .4, .6, .7. Watch mode (.3) and the
jumps (.5) polish it.

These are already in juancode-khpn (Designs panel workflow) and are prerequisites:

- juancode-khpn.1: the visible To: picker and the correct doc-to-agent link.
- juancode-khpn.4: the link survives a restart.
- juancode-khpn.5: the agent caption on the doc row.
- juancode-khpn.6: the durable sent mark. The chat's owner entries record sends durably,
  so this one is superseded once juancode-r9e3.4 lands. It is still worth doing alone only
  if the chat is far off.
