# Live canvas for Designs: evaluation (juancode-wq6i, 2026-12-29)

## Result of the OpenPencil spike (juancode-wq6i.9, embed the OpenPencil SDK)

**It works, and it is now the recommended route.** The OpenPencil editor runs in a `WKWebView` on a
`.fig` the sidecar owns. The owner selects, drags, resizes and edits text while an agent's design
tools change the same doc, and each side sees the other's edits at once. No hard blocker was found.

This replaces options B and D below, which were sized without knowing about `@open-pencil/vue` and
`@open-pencil/collab`. Option A (web designs) stays valid only for screens you can click through; the
OpenPencil canvas does not give that.

| Scope                                                                               | Size (estimate)       |
| ----------------------------------------------------------------------------------- | --------------------- |
| First slice: live canvas behind a switch, agent edits appearing, native chat beside | **4 to 5 sessions**   |
| Full: plus pins, layers and properties, big docs, undo fix, made the default        | **10 to 14 sessions** |

The prototype is on branch `spike/open-pencil-canvas`, in `spikes/open-pencil-canvas` (see its README).
It is throwaway code and is not on main.

### How it fits together

- The sidecar stays the only owner and writer of the file. Agents keep calling `design_call`.
- `@open-pencil/collab` keeps a shared (Yjs) copy of the doc in step with the sidecar's in-memory
  graph. The canvas joins over a WebSocket. We wrote the socket and a small adapter, not a sync
  protocol: about 150 lines in the sidecar and 110 in the page.
- An owner's edit reaches the sidecar's graph, then goes through the same save queue as an agent's.

### What the SDK gives and what we write

| From the SDK, working in the prototype                                         | Ours to write                                             |
| ------------------------------------------------------------------------------ | --------------------------------------------------------- |
| Canvas, selection, drag, resize, snapping, text edit, pan and zoom, undo       | Outline and name on layers the agent touches (prototyped) |
| Editor keyboard shortcuts                                                      | Pins and regions on the canvas                            |
| Layer tree logic, including drag (only listing and selecting was tried)        | The look of the layers list                               |
| Property logic: position, fill, stroke, text, layout (only position was tried) | The look of the properties panel                          |

"Headless" is accurate: the canvas is complete, the panels are not. OpenPencil's own properties panels
are about 12,000 lines on top of the SDK, so ours should stay small.

### Measured

On this Mac while other work was running, in an off-screen `WKWebView`, on copies. Mouse, keyboard and
scroll went in as native events. "On screen" is the renderer reporting the frame as presented.

| What                                  | 633 layers (`chains.fig`) | 13,320 layers (`pebbles-v2-fable.fig`, our biggest) |
| ------------------------------------- | ------------------------- | --------------------------------------------------- |
| Agent edit to on screen, median (max) | 9 to 12 ms (40 ms)        | 60 to 67 ms (137 ms)                                |
| Page load to design shown             | 1.0 to 1.7 s              | 6 to 14 s                                           |
| Web process memory                    | about 0.4 GB              | 1.5 to 1.7 GB                                       |
| Graphics process memory               | 35 to 220 MB              | 49 to 248 MB                                        |
| Sidecar memory, no canvas to canvas   | no clear change (~0.5 GB) | 0.7 to 1.2 GB, 1.9 GB after some edits              |
| Pan and zoom, median time per frame   | 17 ms (60 fps)            | 17 ms, a few slow frames (worst 293 ms)             |

- An edit shows before the agent's own call returns (27 to 40 ms, because that waits for the save).
- The built page is 34 MB on disk, 16 MB of it WebAssembly.

### Both editing at once

| Case                                                         | Result                                                                       |
| ------------------------------------------------------------ | ---------------------------------------------------------------------------- |
| Agent edits the same layer and another while the owner drags | Both kept, on the canvas and in the sidecar's doc                            |
| Owner undoes                                                 | Only the owner's change goes back; the agent's other fields and layers stay  |
| Owner and agent change the **same field**, then owner undoes | **The agent's value is lost.** Needs a fix: juancode-wq6i.16 (undo conflict) |
| Agent deletes the layer being dragged                        | It is gone on both sides, no error                                           |
| Sidecar killed and restarted                                 | Canvas rejoins by itself, same zoom, same layer ids, editing continues       |
| Edit made just before that crash                             | **Lost** if inside the 250 ms save delay; earlier edits are safe             |
| Sidecar away                                                 | Canvas is read-only, so old edits cannot overwrite newer work                |
| File replaced on disk (as git does)                          | Canvas switches to the new content once the sidecar next reads the doc       |
| Two canvases on one doc                                      | Both stay in step                                                            |

### What survives

- **Design chat, doc-to-session links:** stay native and unchanged. They depend on the sidecar's doc and
  events, which keep working. We reasoned this from the code; the prototype has no chat.
- **Agent presence:** works from the existing design events.
- **Comment threads:** they are part of the doc, and one added in the sidecar reached the canvas.
- **Pins and regions:** the data survives, but the markers are drawn in SwiftUI today and must be redrawn
  on the canvas.
- **With no canvas open:** agents work as today; the room exists only once a canvas asks for it.

### Moving from core 0.18 to 0.19

Safe, on the evidence so far. On copies of all 33 designs:

- The layers are the same, and 158 rendered frames show no visible difference (pixelmatch, threshold 0.1).
- Saving without a change writes identical bytes. An edit plus a save changes only the edited fields.
- The sidecar type-checks on 0.19 unchanged, and its 25 design tests pass.
- Rolling back is safe, tested while landing the upgrade (juancode-wq6i.10, core 0.19): see below.

Checked again at the upgrade, on copies of 41 designs (the owner's uncommitted ones too):

- All load. 251 of 256 top-level frames match pixel for pixel at threshold 0.1. The other 5, all in
  `agents-at-work-v3-fable.fig`, differ by 31 to 468 pixels: dotted lines space their dots slightly
  differently. No difference is visible side by side.
- One edit (text and fill) plus a save changes the same fields on 0.18 and 0.19. The one exception: in
  8 files 0.19 also rewrites the schema embedded in the file (`figSchemaDeflated`).
- **0.19-edited files open in 0.18**: all 41 load, render and take another 0.18 edit, and their layers
  read exactly as after the same edit made by 0.18 (apart from that embedded schema).
- `epic-map-astra-v2.fig` has component instances (the spike saw none). 0.19 gives the 6,636 layers
  inside them ids like `I<instance>;<source>` where 0.18 gave short ids like `0:3`. No stored comment
  region pointed at one of them, so none was lost.
- Tools: the same 112 on both, none added or removed. `set_variable`, `export_design_tokens` and
  `import_design_tokens` take new inputs; none gained network or code access.

### `WKWebView`

WebAssembly, WebGL, mouse, keyboard and two-finger scrolling work, under a strict content policy (no
inline or remote scripts, connections only to the sidecar). A `.fig` is data, so no agent JavaScript runs
in the app, which avoids option A's main risk. OpenPencil's own Mac app also runs in a system web view.

### Not tested

- **Pinch zoom and overall trackpad feel by hand.** The SDK handles WebKit's pinch events, but only a
  person can judge it. The owner can, with the prototype.
- ⌘Z inside juancode, where the app's Edit menu may take it first.
- Component instances and embedded images: no design we have uses components.
- Leaving a canvas open for hours.

### Risks

- OpenPencil is at 0.x and moves fast. Pin exact versions and move all its packages together.
- A `render` call still appears in one go. Agents need to draw in smaller steps for it to build up.
- Big docs are heavy. juancode-wq6i.15 (memory on big designs) must land before this is the default.

### Tickets for this route

None is dispatched until the owner approves.

- First slice: juancode-wq6i.10 (move the sidecar to core 0.19), juancode-wq6i.11 (live room in the
  sidecar), juancode-wq6i.12 (live canvas in the Designs panel, behind a switch).
- Then: juancode-wq6i.13 (pins and regions), juancode-wq6i.14 (layers and properties), juancode-wq6i.15
  (memory on big designs), juancode-wq6i.16 (undo conflict), juancode-wq6i.17 (make it the default).
- Useful with either route: juancode-wq6i.7 (watch a new design being made in a worktree).

---

**Everything below is the first evaluation, written before the spike.** Its recommendation and its sizes
for options B and D are superseded; its measurements and security findings still hold. The foreign-origin
hole it describes was ticketed as juancode-wq6i.1 (refuse foreign web origins), now closed.

## First recommendation (superseded)

**Build option A, changed in one way: add web designs as a second kind of doc beside `.fig`,
inside the native canvas we already have.** Do not replace the canvas with a web one.

- A design can be a folder, `designs/<topic>.web/`, holding one React file per screen and a small
  `design.json` that lists the frames. Agents edit it with their normal file tools.
- The sidecar bundles it with esbuild. The native panel shows each frame as a picture, as today, and
  the active frame as a live `WKWebView` you can click through.
- Pan, zoom, minimap, states, compare, chat, pins and doc-to-session links stay native.
- `.fig` docs stay as they are. Nothing is converted.

| Scope                                                                   | Size (estimate)      |
| ----------------------------------------------------------------------- | -------------------- |
| First slice: one web design, live and clickable, updating on every save | **3 to 4 sessions**  |
| Full version: plus pins, element selection, PNGs, new-doc view, skill   | **7 to 10 sessions** |
| Drag and resize that writes back to source (not included)               | +4 to 7 sessions     |

Stop after the first slice and judge it on one real design before paying for the rest.

## What "rigid" probably means

The owner did not define it. **This list is our reading, not something the owner said.**

1. Screens are pictures. The panel shows PNGs (`DesignFrameImage`), so there is no click, hover,
   scroll, typing or navigation.
2. The owner cannot change anything by hand, only comment and ask.
3. Edits arrive as whole-frame swaps, one per tool call, and one big `render` call shows all at once.
4. Agents draw through about 110 OpenPencil tools behind `design_call`, not code they write
   fluently: no components with state, no real data, no loops.
5. A frame has one size. Nothing reflows.
6. A new design made in a worktree is invisible until it lands on the main checkout, so its
   creation cannot be watched. This is true of every option until fixed on purpose.

Option A fixes 1, 3, 4 and 5. Ticket "watch a new design from a worktree" fixes 6. Only drag and
resize, or OpenPencil, fixes 2.

## Comparison

Sizes are estimates in agent sessions. "Reused" means the chat, pins, SSE events and session links.

|                 | A. Web docs in the native canvas (recommended)     | B. `.fig` in a live CanvasKit web canvas                    | C. Keep `.fig`, fix rigid spots    | D. OpenPencil app for `.fig`                           |
| --------------- | -------------------------------------------------- | ----------------------------------------------------------- | ---------------------------------- | ------------------------------------------------------ |
| Owner gains     | Working screens, reflow, edits on each save        | Smooth per-layer updates; a base for dragging layers        | Follow the agent; clearer progress | Real drag and resize today, agent presence             |
| Click through   | Yes                                                | No, unless prototyping is built                             | No                                 | 0.19 plays "working controls" in place (release notes) |
| Drag and resize | Later, costly                                      | Possible, still a full editor to build                      | No                                 | Yes                                                    |
| Granularity     | Per file save                                      | Per layer                                                   | Per tool call, whole frame         | Per layer                                              |
| Reused          | Canvas, chat, events, links; pins need an adapter  | Sidecar side reused; canvas and pin overlays rebuilt in web | Everything                         | Files only; its MCP bypasses our chat, pins and links  |
| Rebuilt         | Bundler route, web view, comment store, PNG helper | Graph sync, camera, overlays                                | Little                             | Nothing, or a large integration                        |
| Main risk       | Agent JS beside a localhost API; two kinds of doc  | Second copy of core in a web process, sync bugs             | May not answer the request         | Two editors writing one file                           |
| Size            | 3-4 first, 7-10 full                               | 8-12                                                        | 2-4                                | under 1 to add "Open in OpenPencil"; 6+ to integrate   |

Other candidates:

- **tldraw 5.7.0**: needs a licence key in production; the free hobby one is for non-commercial
  projects and shows a watermark ([licence docs](https://tldraw.dev/sdk-features/license-key)).
- **@xyflow/react 13.1.0** and **Excalidraw 0.18.1** (both MIT): canvases of nodes and of drawings.
  We already have a pan and zoom canvas (`docCanvas`, `DesignsPanel.swift:766`), so a library
  replaces the part that is not missing.
- **Onlook** (Apache-2.0, active): visual editing of React that writes back to source, the closest
  existing match for drag and resize. It is a whole app whose repo targets Next.js and Tailwind
  ([repo](https://github.com/onlook-dev/onlook)). Useful as a reference for write-back, not to embed.
- **OpenPencil 0.19.0** (MIT, 2026-12-24; we use 0.18.0) added in-place working controls and web page
  import ([release](https://github.com/open-pencil/open-pencil/releases/tag/v0.19.0)). We read the
  notes only and did not test how rich those controls are.

## Trying to break option A

| Attack                                     | Result                                                                                                                                                             |
| ------------------------------------------ | ------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| Is it slow?                                | No. See measurements. The agent's thinking time still dominates, as juancode-jx9m.7 (web surface speed investigation) found; A does not fix that.                  |
| A half-written file blanks the screen      | No. The failed build returns file, line and message; we keep the last good screen and show the error over it.                                                      |
| Agent JS can drive sessions                | **Yes, unless isolated.** This is the serious one. See Security.                                                                                                   |
| An edit resets what you clicked            | Yes. A save reloads that frame and loses its React state. Vite's React refresh would keep it but adds a dev server per project. Accept at first.                   |
| We cannot tell which agent saved a file    | True. `design_call` carries a session id; a file save does not. Attribute to the doc's linked session, marked as likely, and link when the agent takes a snapshot. |
| juancode is SwiftUI, so React is not reuse | True. For juancode's own UI these stay mockups, like `.fig`. Real component reuse only helps web projects, and is not in this plan.                                |
| Agents drift into building whole apps      | Real. The skill must keep a design to screens with fake data and no network.                                                                                       |

## Measured

Throwaway script, not committed: 12 trivial React screens of about 150 rows, esbuild 0.28.x, React 19,
one `WKWebView` on this Mac. Real designs will be heavier.

| What                                            | Result                                                     |
| ----------------------------------------------- | ---------------------------------------------------------- |
| File save to new screen rendered                | 56 ms median, 81 ms max (20 saves); rebuild is 15 ms of it |
| 12 screens, first build and render              | 1.27 s                                                     |
| Memory with 12 live screens                     | WebContent 217 MB, GPU 23 MB, esbuild 251 MB               |
| New helper process to a PNG on disk, one screen | 323 to 375 ms (6 runs)                                     |
| Element to source position                      | esbuild emits file and line per JSX element                |

"Rendered" means React committed and the page reported back, not a measured screen refresh. The
esbuild figure is with 12 build contexts held open; bundling all frames in one build should cost
less, which we did not measure.

Also confirmed: there is no `WKWebView` or `import WebKit` in `apps/native` or `apps/ios` today.

## Live interactions: two different costs

- **Clicking through working screens** comes with option A. It needs an Interact / Comment switch,
  because the same click cannot both press a button and drop a pin. Included in the first slice.
- **Selecting an element and telling the agent about it** ("make this wider", with file and line)
  is about 1 session on top of pins. It is probably most of the value of dragging.
- **Drag and resize that writes to source** is the expensive part, 4 to 7 sessions. A list of 150 rows
  is one source line; sizes come from flex, tokens or props rather than numbers; and the write can
  collide with an agent editing the same file. A narrow version (literal sizes and plain text only)
  might be 2 to 3.

If the owner mainly wants to drag, that changes the answer: add "Open in OpenPencil" for `.fig`
first. Test beforehand whether the app overwrites agent edits made while it has the file open.

## Seeing the agent work

- **A** updates per file save. Agents usually make several small edits, so a screen builds up in
  steps, but a screen written in one go appears in one go. Streaming partial files is not worth it:
  half a JSX file does not compile.
- **B** and **D** update per layer. **C** stays per tool call.

## What carries over in option A

| Piece                     | Status                                                                                                                    |
| ------------------------- | ------------------------------------------------------------------------------------------------------------------------- |
| Chat log, turns, delivery | Reused; keyed by path. `turnPrompt` needs wording for files instead of `design_call`.                                     |
| Pins and regions          | UI reused. Storage changes: `.fig` keeps comments inside the file, web docs need a `comments.json` in the folder.         |
| Touched-frame events      | Same SSE event, sent by a file watcher. A shared file touches every frame that imports it; esbuild's metafile says which. |
| Doc-to-session links      | Reused; see attribution above.                                                                                            |
| PNG for agents            | New: a small Swift helper that renders one frame and exits. It works with the app closed and leaves nothing running.      |
| Phone and iOS             | No design screens there today, so nothing is lost. PNGs would serve them later; agent JS should not be sent to them.      |
| Git diffs                 | Better: readable text instead of a binary `.fig`.                                                                         |

## Where the bundler lives

- In the sidecar, through esbuild's API. No dev server and no port. esbuild runs as one child process
  tied to the sidecar; dispose of a doc's build when it is idle, like `.fig` docs are dropped now.
- Prefer it to Vite: Vite runs the project's config files as code and wants a server per project.
- Designs in other projects work the same way. React comes from the sidecar's own copy, so the project
  needs no `node_modules`. Imports are limited to the design's folder and that React copy.
- The app closes the web view when the doc closes, which ends its WebContent process.

## Security

Agent-written JS would run beside APIs that can type into sessions. Tested from a page in a
`WKWebView`, against a dummy localhost server:

| Setup                                               | What reached localhost                             |
| --------------------------------------------------- | -------------------------------------------------- |
| No protection                                       | POST, WebSocket, image, beacon and form submission |
| CSP only                                            | A page navigation (GET)                            |
| CSP and sandboxed iframe                            | A frame navigation (GET)                           |
| CSP, sandboxed iframe and a native navigation guard | **Nothing**                                        |

So all three layers are required. The sandboxed frame also could not read the host page, **but it
could still call the native message handler**. The app must accept messages only from the main frame
and treat their content as untrusted.

**Existing hole, independent of this work:** `:4280/ws` accepts a WebSocket with a foreign `Origin`
(live handshake with `Origin: https://evil.example` returned 101). It relays `input` and `create`
messages, and `RemoteAuth` checks proxy headers and Host but not Origin. A web page open in a browser
on this Mac may therefore be able to drive sessions, subject to the browser's own local-network
rules, which we did not test. The daemon's `:4290/ws` also returned 101 to the same handshake. This
should be fixed whatever is decided here, and before any agent JS runs in the app.

## Existing `.fig` docs

Coexist. `.fig` remains right for quick static mockups and anything opened in OpenPencil. No
automatic conversion: OpenPencil can export HTML and JSX, but we did not test the quality, and a static
export has no behaviour anyway. When an old design
needs to become interactive, an agent rebuilds that screen using the `.fig` export as reference.

## Phases

1. **First slice (3 to 4 sessions):** origin check; web docs in the sidecar; live frame in the panel.
   Text chat works; pins do not yet, and inactive frames are named placeholders until the PNG helper
   exists. Done when an agent edits a real screen and the owner watches it
   change and clicks through it.
2. **Decide:** keep going, or stop having spent only the slice.
3. **Rest (4 to 6 sessions):** PNG helper; pins and comments; element selection; watching new designs
   from worktrees; the `juancode-designs` skill.

What drives the numbers: the native panel assumes a frame is a PNG with an id from a `.fig`, and about
eight functions in `design.ts` need a second implementation. The unknowns are web view scaling inside
the zoomed SwiftUI canvas and gesture conflicts between the page and the canvas.

## Risks

- Two kinds of doc means agents must choose. The skill needs one clear default.
- Zoomed web content and trackpad gestures may feel worse than the PNG canvas. The slice tests this.
- Memory: around 0.5 GB with 12 live screens here. Hence one live frame, pictures for the rest.
- WebKit and the esbuild binary become dependencies of the app and the sidecar.

## Open questions for the owner

1. Is clicking through working screens the main need, or moving and resizing things by hand?
2. Once web designs work, should agents make new designs as web docs by default, or only when asked?
3. Should the localhost WebSocket origin fix go ahead now, even if the canvas does not?

## Tickets

Under juancode-wq6i (live React canvas evaluation). None is dispatched until the owner chooses.

- First slice: juancode-wq6i.1 (refuse foreign web origins on localhost), juancode-wq6i.2 (web docs in
  the sidecar), juancode-wq6i.3 (live clickable frame in the panel).
- Rest: juancode-wq6i.4 (PNG helper), juancode-wq6i.5 (pins and comments), juancode-wq6i.6 (select an
  element, send its source line), juancode-wq6i.7 (watch a new design from a worktree),
  juancode-wq6i.8 (teach the designs skill).
