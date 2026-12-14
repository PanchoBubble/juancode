# Agents at work map: performance plan

Ticket: juancode-m3mt.6 (map performance: decouple top panels from the map, event driven, no polling).
Written 2026-12-14 against `fe6f2a1d`. Paths are under `apps/native/Sources/` unless noted.

## How this was measured

From the code. Driving the owner's live app under load was not practical: other sessions were
editing the map (juancode-m3mt.2, zoom above 50% as pure camera scale), and the app in use is the
owner's own. The map has no body counters yet. `PerfMonitor` (⌥⌘P, `JuancodeApp/PerfMonitor.swift:71`
`recordBody()`) can already count bodies per second, but `AgentMapView` does not call it. The first
child ticket adds that, so each later fix can show its numbers before and after.

## Short answer

1. **Yes, the panels redraw the map, and the map redraws the panels.** `AgentMapView` is one view.
   Its `body` (`JuancodeApp/AgentMapView.swift:1121-1361`) builds the header, the live-now strip, the
   right panels (PRs, Designs, Tickets, Assistant), the session panel with its terminal, the overlays
   and the three Canvas layers. Every model property any of them reads is a dependency of that one
   body, and so is every `@State` (camera, hover, flight). A change to any of them recomputes all of it.
2. **The map polls.** The live tool cues ask the daemon every 2.5 s. Designs lists every 15 s
   (every 2.5 s while its push stream is down). The PRs loop wakes every 30 s. None of these
   checks whether anything changed before it writes, so each round wakes the whole map body.
3. **Motion repeats work on every frame.** While a layout tween (`PebbleLayoutTween`) or a camera
   flight runs, a full `AgentMapScene` is rebuilt up to four times per frame at 60 fps.

## Findings, most costly first

### F1. Pan, zoom and hover re-run the whole screen, panels included (highest)

- `camera` is `@State` on `AgentMapView` (`AgentMapView.swift:995`). It is written on every drag
  event (`:1803`), every pinch step (`:1819`) and every scroll or ⌘-scroll tick (`:1911`, `:1919`).
  `hovered`, `hoveredLabel`, `hoveredChain` and `hoverScope` are `@State` too, written as the pointer
  crosses pebbles (`:1887` onward).
- Each write re-runs the whole `body`:
  - `model.agentMapProjectGroups(map)` walks every session (`AppModel.swift:6489`).
  - `MapProjects.showing`, `MapNavigation(map)` and the `sessionById` dictionary.
  - `cache.scene(...)` folds the map (`MapShelf.fold`) and compares it in full with `==` against the
    last map before it can return the cached scene (`AgentMapView.swift:620-626`).
  - `prRows`, plus `LinkFlowPlan.build`, `motion.update` and the per-session `context` dictionary
    built from `model.sessions` (`:1709`).
  - It rebuilds the header, the live strip, every overlay, the open right panel and the session
    panel, terminal host included.
- The result: panning a large map re-diffs the PRs list and the terminal panel at event rate, and
  hovering does the same once per pebble crossed.

### F2. Panel data redraws the map (the owner's suspicion, confirmed)

These reads happen inside `AgentMapView.body` (through `header`, `tabs`, the panel builders and
`onChange` keys), so a change to any of them invalidates the Canvas layers:

| Read | Where | What changes it |
|---|---|---|
| `model.viewerPrs.rows.count` | `AgentMapView.swift:1405`, `:2341` | PRs loop, `viewerPrs = result` on every fetch even when equal (`AppModel.swift:3192`) |
| `model.designs.unseenCount` → `docs` | `:1405`, `:2344`; `DesignsPanel.swift:92` | Designs poll: `docs = listed`, `loaded = true` and `pages = pages.filter` every round, even when equal (`DesignsPanel.swift:159-171`) |
| `model.designs.shown` | `:1146`, `:1356-1357`, `:2318` | opening or closing a design |
| `model.assistantQuestions`, `model.proseQuestions` | `:1347` | handoff frames, prose questions |
| `model.agentMapSidebarProject` | `:1337`, `:2364` | sidebar selection; calls `liveSession`/`core.session` on every body |
| `model.sessions` (usage) | `:1709`, `:1441`, `:2370` | every title or usage meta patch for any session |
| `model.viewerPrsFetchedAt`, `viewerPrDecisionIDs` | PRs panel builder | PR fetches |

The Tickets panel builder also does `model.sessions.first(where:)` inside a loop over every map
session (`:1441`). That is O(N·M) on every body while Tickets is open.

### F3. `model.agentMap` is a getter that compares everything on every read

`AppModel.swift:6429`: each read builds an `AgentMapInputs` key and compares it, using `==`, with the
memoized one. The key holds `sessions` (all loaded rows), `activities`, `chains`, `handoffs`,
`tracked`, askers, stuck, acknowledged and pinned. The getter runs on every map body (F1 rates), and
`onChange(of: selected)` reads it again (`AgentMapView.swift:1344`).

Reading `activities`, the whole dictionary, also makes the map depend on every session's activity.
That input is legitimate, since states are drawn, but through F1 and F2 it also redraws the panels.

Several writers assign without checking for a change, so `@Observable` notifies anyway:
- `sessions = merged` in `applyRefresh` (`AppModel.swift:995`), which runs on every create, exit and
  adopt;
- `chains = book` (`:6638`);
- `chainHandoffs = book` (`:6406`).

### F4. Each motion frame rebuilds the scene several times

While a tween runs, `hasMoves` is true. On every 60 fps tick, each of the three Canvas layers calls
`cache.frame(zoom, at:)` (`AgentMapView.swift:1762`), and so does the overlay `TimelineView`
(`:2063`). `frame` constructs a fresh `AgentMapScene` (hulls, rim tabs, labels, link geometry) from
the interpolated layout (`:611-617`). Tween frames are never cached. That is **4 scene builds per
frame for 0.36 s** on every layout change. A burst of map updates retargets the tween up to 3 times
(`:693-706`).

During a camera flight or a pinch below `MapCompaction.identityZoom`, each frame has a new
`drawn.zoom`. `cache.compacted(zoom)` is keyed by the exact `Double`, so each frame misses and
builds a new scene (`:767-786`). The 48-entry LRU only churns. juancode-m3mt.2 (zoom above 50% as
pure camera scale) removes this for zooms above the compaction range; below it, the problem stays.

### F5. Polling that feeds the map

| Loop | Where | Rate | Notes |
|---|---|---|---|
| Live tool cues | `AgentMapLiveActivity.swift:28-46`, started at `AgentMapView.swift:2123` | up to 12 `recentToolRecords` RPCs every 2.5 s while anything works | `readAt = Date()` is written every round even when nothing changed, so the strip and cues re-render every 2.5 s; the plan, and the poll with it, restarts on every pan that changes what is on screen |
| Hover / selection action | `AgentMapView.swift:1352`, `readAction` `:2535` | one RPC per hovered pebble | a hover-driven read |
| Designs list | `DesignsPanel.swift:116-129`, started at `AgentMapView.swift:1360` | 3 s tick; lists every 15 s, or 2.5 s when the stream is down | an SSE stream exists (`listen`); the poll is the fallback but always runs |
| Viewer PRs | `AppModel.swift:3200-3209` | 30 s tick; fetch gated by policy | writes `viewerPrs` even when equal (F2) |
| Motion wake | `AgentMapView.swift:1781` | one per motion end | fine: bounded, a one-shot |

The daemon's `stuck`, `chains` and `handoffs` frames are pushed, not polled
(`JuancodeClient/RustCoreChains.swift:279` dedupes stuck). The fix for those is only the
write-on-change in F3.

### F6. Smaller items

- `AgentMapTuckedHandle.swift:209`: a 60 fps `TimelineView` per tucked looping session. It is small
  but runs while anything is tucked and working.
- The sidebar's `AgentWorkPulse` (`AgentWorkPulse.swift:28`) ticks at 10 fps per working row. It sits
  outside the map, but it shares the main thread.
- What is already right: the idle map pauses all three layers (`AgentMapView.swift:1730-1736`), and
  the static field layer ticks only for flights, eases and tweens.

## Target architecture

1. **The map's state lives apart from panel state.** A `@MainActor @Observable final class MapStore`
   is owned by `AppModel`. It holds the built `AgentMap`, groups, `MapNavigation`, the context
   fractions and the tally. Event handlers rebuild it: the session meta patch or refresh, activity,
   chains, handoffs, tracked, stuck, acknowledged and pinned. Rebuilds are coalesced to one per main
   runloop turn and assigned only on a real change. There is no compare-everything getter. The
   Canvas reads only `MapStore`.
2. **`AgentMapView` is split into siblings that do not share dependencies.**
   - `MapCanvas` reads `MapStore` and a view-state box.
   - `MapHeader` reads the counts: PRs, unseen designs, Needs you.
   - `MapRightPanel` reads its own model.
   - `MapSessionPanelHost` holds the terminal.
   - `AgentMapLiveStrip`.

   Camera, hover and flight move from `@State` on the parent into a view-state class. Its fields are
   read only inside the Canvas and `TimelineView` closures and the overlays that need them, so a pan
   redraws only the canvas and overlays, never the panels.
3. **Motion is computed once per frame.** One `TimelineView` tick produces one scene; the three
   layers and the overlays share it. Compacted scenes are keyed by a quantized zoom (e.g.
   log-spaced steps), so flights and pinches hit the cache.
4. **No polling for the map.** The daemon pushes tool-record changes for live sessions (a wire event
   next to `activity`), and the cues and hover chip read the pushed value. Designs polls only while
   its SSE stream is down. PRs keep their policy loop but write only on change.

## Child tickets

Filed under juancode-m3mt (Agents at work map round 3).

1. juancode-m3mt.16: **Map perf counters.** Signposts plus `PerfMonitor.recordBody` in the map body, the Canvas
   layers, `cache.scene`, `cache.frame` and `cache.compacted` builds. A baseline is recorded in the
   ticket.
2. juancode-m3mt.17: **Split AgentMapView** so hover, pan and zoom never re-run the panels, and panel data never
   re-runs the Canvas. Depends on juancode-m3mt.16 (counters) and juancode-m3mt.2.
3. juancode-m3mt.18: **Equal-write guards and Tickets panel O(N·M).** Quick wins: `sessions`, `chains`,
   `chainHandoffs`, `viewerPrs`, Designs `docs`/`pages`/`loaded`, live `readAt`. Independent.
4. juancode-m3mt.19: **MapStore.** An event-fed, coalesced map model replaces the `agentMap` compare-on-read getter.
   Depends on juancode-m3mt.17 (the split).
5. juancode-m3mt.20: **One scene per motion frame** shared by layers and overlays, plus quantized compacted-zoom keys.
   Depends on juancode-m3mt.17 (the split) and juancode-m3mt.2.
6. juancode-m3mt.21: **Push live tool records from the daemon.** This drops the 2.5 s cue poll and the per-hover
   read; Designs polls only while its stream is down. Independent of the Swift split.

Plan around in-flight work: juancode-m3mt.2 (zoom above 50% as pure camera scale) rewrites
`compacted`/camera code in `AgentMapView.swift`, so juancode-m3mt.17 (split) and juancode-m3mt.20 (one scene per frame) wait for it.
juancode-m3mt.1 (remove the empty right panel) has landed (`fe6f2a1d`). juancode-m3mt.5 (map
transitions proposal) will add motion; juancode-m3mt.20's one-scene-per-frame rule is what keeps that
affordable.

## Measured (2026-12-14, juancode-m3mt.22)

Captured against the owner's live running `juancode.app` (PID `83731`, built at `83bf96e8-dirty`)
with `xcrun xctrace --template "Time Profiler"` across three windows:
- **Idle + Designs viewer (20 s)**: `4,022 ms` Main Thread CPU (20.1% wall), 0 hangs >250 ms.
- **Active map with working handed-over pebbles (22 s)**: `4,289 ms` Main Thread CPU (19.5% wall),
  **1 full Hang: `522.6 ms`** at `t=11.141 s` (plus `229 ms` at `1.0 s` and `222 ms` at `21.14 s`).
- **Interactive hover/pan/zoom on the map (22 s)**: `6,606 ms` Main Thread CPU (30.0% wall,
  `mouseMoved` `349 ms`, `scrollWheel`/`magnify` at `t=12.3 s`), **1 Microhang: `345.8 ms`** at
  `t=14.334 s`.

Live daemon dataset during capture (`~/.juancode/rust-core/juancoded-rust.db` + `:4280/api/sessions`):
**807 loaded sessions** (3,161 in DB, 7 running), **450 chains**, **1,128 handoffs** (**560** to
human, **529** open to human). Every hotspot below was verified still present on `main` (`a7a87323`).

### HUD baseline (`juancode-f9st`)

PID `83731` had been running since before `juancode-m3mt.16` (map perf counters, `b1c6561b`), so
the `⌥⌘P` map HUD counters were not in the profiled binary. `juancode-f9st` (record the map perf
HUD baseline) remains open for a post-relaunch capture.

### Top measured hotspots vs. the plan

| Rank | Measured Main Thread cost (idle / active / hover-pan; inside hangs) | Exact location (`apps/native/Sources/`) | Covered by original plan? | Fix ticket |
|---:|---|---|---|---|
| **1** | **522.6 ms Hang** (`t=11.141 s`) + **345.8 ms Microhang** (`t=14.334 s`) + 10 s `220+ ms` spikes | `JuancodeApp/AgentNotifier.swift:238` (`reconcileRouter` writes `routerPosted = posted` → `UserDefaults.standard.set` every 10 s from `AppModel.swift:5138` even when unchanged) | **Missed** — posts `NSUserDefaultsDidChangeNotification`, invalidating all 50+ `@AppStorage` views app-wide in one synchronous turn | **juancode-m3mt.27** (P0) |
| **2** | **`1,144 ms`** (26.7% active): `AgentMapView.draw` `506 ms` (`dockedShell` `320 ms`, `PebbleArt.draw` `105 ms`) + `RBLayer`/Metal `491 ms` + WindowServer IPC `147 ms` | `JuancodeApp/AgentMapLinks.swift:518` (`ctx.draw(Text("»"))` at 60 fps = 65% of Canvas draw); `AgentMapPebbleArt.swift:70-76` (`ctx.resolve(Image)` per pebble/frame = `49 ms`); `AgentMapView.swift:1900` (60 fps full-window `.moving` layer for slow ambient loops) | **Missed** — none of `.17`/`.19`/`.20` touches Canvas text/image resolution or `.moving` cadence | **juancode-m3mt.28** (P1) |
| **3** | **`626 ms` / `306 ms` / `444 ms`** (15.6% idle, 7.1% active, 6.7% hover; **`64 ms` & `66 ms` inside the two hangs**) | `JuancodeClient/ChainHandoff.swift:181-200` (`isQuestion` → `sessionNotification` scans `\n` + grapheme `hasPrefix`/`hasSuffix` across 529–560 handoffs); `AppModel.swift:6277` (`assistantQuestions` checks `isQuestion` before `isOpen`, unmemoized, read ~8×/flush); `GitHubQueueRail.swift:460-461` (`stripHelp` called twice per strip button, `92 ms`/`62 ms`) | **Partially missed** — `.19` (`MapStore`) stops `AgentMapView` from calling `openQuestionAskers`, but leaves `ChainHandoff.isQuestion`, `assistantQuestions`, `SidebarView`, `NeedsYouPanel`, `AssistantGroup`, and `RightRailPanels` scanning 560 handoffs every flush | **juancode-m3mt.29** (P1) |
| **4** | **`446 ms` idle** (`designProjects` `286 ms`, `agentMapProjectGroups` `160 ms` / `60 ms` active / `118 ms` hover) | `JuancodeApp/DesignsPanel.swift:16` (`designProjects` unmemoized `O(sessions)`); `JuancodeApp/AgentMapProjects.swift:145` (`isControlPath` calls `NSString.standardizingPath` → `NSPathStore2` NFC slow path, `151 ms` idle); `JuancodeApp/ProjectGrouping.swift:13` (`URL(fileURLWithPath:)` runs **`lstat()` syscalls on Main Thread**, `47 ms` idle) | **Partially covered** — `.19` (`MapStore`) removes `agentMapProjectGroups` from map bodies, but misses `designProjects`, `isControlPath`, and main-thread `lstat()` in `projectCwd` | **juancode-m3mt.30** (P1) |
| **5** | **`165 ms` / `104 ms` / `80 ms`** (`29 ms` inside the 522.6 ms Hang) | `JuancodeApp/PrTriage.swift:59-61` (`parseIso8601` calls `ISO8601DateFormatter`, which clones ICU `DateFormatSymbols` on every call on macOS 27: `102 ms` idle / `54 ms` active / `65 ms` hover); `AppModel.swift:7803` (`resolveRepoFolder` scans `repoNwoByCwd` + `standardizingPath` 3+ times per `PrLine`: `13 ms` in Hang, `67 ms` hover) | **Missed** — PR panel rows re-run during the 10 s storm and on PR/rail updates | **juancode-m3mt.31** (P2) |

### What each planned ticket fixes (measured share)

- **juancode-m3mt.17 (Split `AgentMapView`, shipped in `43588a42`)**: decouples the header, right
  panels and session panel from map pan/zoom/hover, and keeps panel data off the Canvas. Because
  `camera` and `hover` stayed `@State` on `AgentMapView`, pan/hover still re-run `AgentMapView.body`
  (`182 ms` in the 22 s hover/pan capture) until `.19` lands.
- **juancode-m3mt.19 (Event-fed `MapStore`)**: fixes the largest **planned** share of map body CPU —
  eliminates `AppModel.agentMap` (`295 ms` idle / `134 ms` active / `190 ms` hover; `26 ms` inside
  each hang) and `AppModel.agentMapProjectGroups` (`160 ms` / `60 ms` / `118 ms`) from `AgentMapView`,
  and stops the map from triggering `openQuestionAskers` → `assistantQuestions` on pan/hover.
- **juancode-m3mt.20 (One scene per motion frame + quantized compacted zoom)**: measured small in
  these 64 s of live use (`AgentMapLayoutCache` + `AgentMapScene` were `12 ms` during the zoom/pan
  window, `1 ms` in the active window) because no sustained layout-tween burst or below-50% flight
  ran during capture. Still worth keeping for layout transitions (`juancode-m3mt.5`), but lower
  leverage than the five newly filed tickets above.

### New child tickets filed from profiling

- **juancode-m3mt.27** (P0): stop unconditional 10 s `UserDefaults` write in `AgentNotifier.reconcileRouter` (eliminates the 220–523 ms full-app `@AppStorage` hang).
- **juancode-m3mt.28** (P1): replace `Text("»")` in `dockedShell` with a vector `Path`, resolve provider icons once per frame in `PebbleArt.draw`, and tick ambient-only `.moving` at 30 fps.
- **juancode-m3mt.29** (P1): fast UTF-8 prefix check in `ChainHandoff.sessionNotification`, check `isOpen` before `isQuestion` + memoize `AppModel.assistantQuestions`, and avoid duplicate `stripHelp` calls in `RightRailPanels`.
- **juancode-m3mt.30** (P1): pure-Swift `projectCwd` (no main-thread `lstat()`) and `MapProjects.isControlPath` (no `NSPathStore2` bridging), plus memoized `AppModel.designProjects`.
- **juancode-m3mt.31** (P2): fast ASCII ISO-8601 parser in `PrTriage.parseIso8601` (no ICU `DateFormatSymbols` clone per call) and memoized `AppModel.folder(forRepo:)`.

