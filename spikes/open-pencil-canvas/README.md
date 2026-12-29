# Spike: the OpenPencil editor on the sidecar's `.fig` (juancode-wq6i.9)

Throwaway code. It is not wired into juancode and must not be merged. Findings are in
`docs/designs-live-canvas-evaluation.md` on main.

## Try it

You need Node 22+, pnpm and Xcode's `swiftc`. From this folder:

```sh
./try.sh ../../designs/chains.fig     # opens a COPY; your file is never written
node agent.mjs                        # in another terminal: a pretend agent draws a card
```

The first run installs packages and builds the page. Then click a layer, drag it, pull a handle,
double-click text, pinch or ⌃-scroll to zoom, press ⌘Z. Close the window to stop everything.
`PORT=4400 ./try.sh …` uses another port (pass the same `PORT` to `agent.mjs`).

Run `agent.mjs` while you drag something: both edits should stay, and ⌘Z should take back only yours.

## What is what

- `server/design.ts`: a copy of the sidecar's file; the changes are marked `spike:`.
- `server/room.ts`: the new part. It keeps an `@open-pencil/collab` room in step with the in-memory doc.
- `server/index.ts`: stands in for the sidecar's HTTP routes and serves the page.
- `web/`: the canvas page. `web/room.ts` joins the room and rejoins after a restart.
- `host/main.swift`: a window with a `WKWebView`; with `--test` it runs a script off screen.
- `test/`: the scripts behind the measurements:
  `SPIKE_TEST=1 ./try.sh ../../designs/chains.fig --test test/drag-resize-undo-text.js`.
  `crash-and-reconnect.js` and `two-canvases-comments-variables.js` also need something to restart the
  server when it exits, which `try.sh` does not do.
