# Agents at work map: transitions proposal

juancode-m3mt.5 (proposal: transitions and animations on the map), 2026-12-14. A written plan
only; no app code changed. Everything here builds on what already ships.

## What already moves (do not rebuild)

| Motion | Where | Curve / duration | Reduce Motion |
|---|---|---|---|
| Whole-layout tween: seats, hollows, grounds, kept rings, compacted seats; new pebbles leave their dispatcher, new hollows open from radius 0 | `PebbleLayoutResult.interpolated(from:t:)` (`JuancodeCore/PebbleLayoutTween.swift`), driven by `AgentMapLayoutCache.Tween` (`AgentMapView.swift:555`) and `frame(_:at:)` (`:610`) | cubic ease-out, 0.36 s; a tween in flight is retargeted from where it is, up to 3 deep (`startTween`, `:692`) | none (`animate: !reduceMotion` at `:1135`) |
| Status change cross-fade, starting pebble settles, process end shrinks to its shell, Failed shakes, finish pulse | `PebbleMotion` (`AgentMapMotion.swift`) | quad ease-out 0.18 / 0.32 / 0.24 / 0.24 s, pulse 6 s | none recorded |
| Camera flights: travel, Fit, +/- steps, minimap click, focus recentre, select off-screen | `CameraFlight` (`AgentMapMotion.swift`), `fly(to:)` / `flyToFit` (`AgentMapView.swift:1637`) | cubic ease-out 0.32 s (steps 0.22 s), zoom geometric | instant |
| Panel open/close/beside push/Work-Focus | `AgentMapPanelMotion` + `.animation(panelAnimation, value: panelMotion)` (`:1268`) | ease-out 0.22 s, PTY resize deferred until rest | instant |
| Selection and focus-lens highlight | `HighlightEase` (`:1742`) | own durations | instant |
| World-anchored overlays (origin pills, cues, cards) | overlay `TimelineView` (`:2061`) draws `cache.frame` and the flying camera | follows the above | follows |

Ticking is already demand-driven: the canvas layers only tick while a tween, flight, ease or
loop runs, and `.task(id: wake)` pauses the timeline after the last one-shot ends
(`AgentMapView.swift:1754`). Every proposal below must keep that: each new motion exposes an
end date that joins `wake`.

## Where the map still jumps, and why

1. **The auto-fitted camera snaps on every layout change.** While the owner has not panned or
   zoomed, `camera == nil` and the view draws `cache.fit(in:insets:)` (`:1167`). `fit` is
   memoised in `fits`, which is cleared whenever the geometry changes (`:688`). So a new
   session, a departure, a filter change or a fold re-fits at once: zoom and offset jump in one
   frame while the pebbles ease inside the new camera. This is the most visible "jumpy" case on
   a map left alone, which is how it is mostly watched.
2. **Leavers vanish.** `interpolated` only knows the new layout's items ("Leaving items are
   already gone", `PebbleLayoutTween.swift:6`). A departed or archived session, a worker folded
   onto its shelf when it finishes (`MapShelf.fold`, `:625`), a group dropped by the project
   filter or Live only, and a closed chain's hollow all disappear in one frame while their
   neighbours ease into the gap. `PebbleMotion.update` also drops their status change
   (`changes.filter { current[$0.key] != nil … }`).
3. **Labels reshuffle mid-tween.** `drawLabels` (`:2801`) runs the greedy `MapLabelPlacer`
   per frame against moving pebble rects, so during a 0.36 s tween a label can flip between
   full, truncated and hidden, or lose its slot to a neighbour, several times. (Inferred from
   the code; not yet seen on screen.)
4. **Labels pop at 30 % zoom.** Session labels draw only when `cam.zoom >= 0.3` (`:2826`), a
   hard step while zooming or flying across it.
5. **Burst updates snap.** Past 3 retargets inside one tween the old end snaps to its target
   (the `shortcut:` at `:697`). Dispatching four or five workers in a second does exactly that.
6. **The minimap jumps.** `AgentMapMinimap` draws the target scene (`f.scene`) and the target
   camera's viewport (`:2226`, `:2263`), so during a tween or flight its dots and viewport box
   jump to the end while the map eases, and its own fit (`bounds`) rescales in one frame.
7. **Panel open and its rescue flight disagree.** The panel slides 0.22 s ease-out; when it
   covers the selection, `onChange(of: pw)` (`:1284`) starts a 0.32 s cubic flight. Two curves
   on one gesture read as a stagger. Closing a panel only widens the map: no jump, nothing to do.
8. **Status-driven layout side effects** are cases 2 and 1 again (fold on finish, Live only),
   not a new mechanism. The status visuals themselves already ease.

Not jumpy today, and left alone: zoom-driven compaction is continuous (`MapCompaction`
interpolates diameters and pads between `compactZoom` 18 % and `identityZoom` 80 %, ring
membership fixed at 18 %), chain regrouping (a pebble keeps its id and lerps to its new
hollow), shelf expand/collapse and selection/focus highlight.

## Proposed transitions

Shared rule: one clock. Anything that follows a layout change uses the layout tween's start and
its 0.36 s cubic ease-out, so the camera, leavers, labels and minimap land on the same frame as
the pebbles. Camera-only moves keep `CameraFlight`'s 0.32 s.

### T1. Auto-fit follows the layout (impact high, effort S)

- **Trigger:** `camera == nil` and the fitted camera for the current map size differs from the
  one drawn last (layout change, filter, fold, window or panel width).
- **What moves:** zoom and offset, from the old fit to the new one.
- **Curve:** `CameraFlight` with the layout tween's duration (0.36 s) and start when a tween is
  running, else 0.32 s.
- **How:** keep the last drawn fit in view state; when the new fit differs and the user is not
  dragging, set `flight = CameraFlight.chain(from: flight, currentTarget: lastFit, to: newFit, …)`
  and leave `camera == nil`, exactly as `flyToFit` (`:1645`) already does. Window live-resize
  stays 1:1 (skip while the window is resizing, as panel drags are skipped).
- **Reduce Motion:** `chain` returns nil, so the snap stays.
- **Cost:** one extra `fit` per layout change (already memoised); the flight ticks the canvas
  layers that already tick for the tween.

### T2. Leavers exit instead of vanishing (impact high, effort M)

- **Trigger:** a pebble or hollow in the tween's old end that is missing from the new end.
- **What moves:** the leaver shrinks to radius 0 and fades out at its old seat; a leaver that
  folded onto a shelf travels to its shelf chip instead (the inverse of a new pebble leaving
  its dispatcher); a leaving hollow shrinks to radius 0 toward its dispatcher's centre, so its
  ground hull closes instead of snapping.
- **Curve:** the layout tween's (0.36 s cubic), opacity linear to 0 by 0.6 of it.
- **How:** in `interpolated`, append old-only pebbles and hollows with a `leaving` progress
  (a new field on `PebbleLayoutResult.Pebble`, defaulting 0); `AgentMapLayoutCache` merges the
  old `Inputs.sessions`/`chains` for those ids into the frame scene so they can draw.
  Hit-testing, `compacted()`, accessibility and `PebbleMotion` stay on the target scene, so a
  ghost is never clickable. Ghosts draw no label, link or tether.
- **Reduce Motion:** no tween, so no ghosts (unchanged). See R below for an optional dissolve.
- **Cost:** a few extra pebbles per frame, at most the number that left in this tween; the
  0.15 ms per 42-pebble frame measured in juancode-8f6n.3 (layout tween) grows linearly.
- **Test:** a Core test in `PebbleLayoutTweenTests` that a leaver is present mid-tween with a
  shrinking diameter and absent at t = 1, and that a folded leaver ends at its shelf anchor.

### T3. Labels hold still through a tween (impact medium, effort S–M)

- **Trigger:** any layout tween.
- **What moves:** label text and side are chosen once on the target scene (the label placer's
  decision) and drawn at each pebble's interpolated position; labels of new pebbles fade in
  over the last third of the tween; labels of leavers do not draw.
- **How:** run `MapLabelPlacer` once per tween target (cache it beside `Tween`), store per-id
  `(text, anchor, offset from pebble centre)`, and let `drawLabels` translate those during the
  tween instead of re-placing. Back to per-frame placement when the tween lands.
- **Reduce Motion:** nothing tweens, nothing changes.
- **Cost:** saves the per-frame greedy placement during tweens.
- First confirm the flicker on screen (a dispatch burst at 50–80 % zoom); if it does not show,
  drop T3.

### T4. Label fade across the 30 % threshold (impact medium, effort XS)

- Replace the step at `cam.zoom >= 0.3` with an opacity ramp from 0.26 to 0.32 (draw nothing
  below 0.26). Zoom is already continuous, so this needs no clock. Same for any other
  zoom-gated chrome found while doing it (rim tab text, shelf counts).
- **Reduce Motion:** keep it; it follows the user's own zoom, not an animation.

### T5. Bursts never snap (impact medium, effort S)

- Replace the depth-3 cap: on a retarget past the cap, materialise the running blend at the
  zoom key being drawn into a plain `Ends` and start the new tween from that value (the key
  changes only if the user zooms in the same 0.36 s; then fall back to today's snap). This
  removes the `shortcut:` and keeps the closure chain bounded.
- **Test:** `AgentMapLowZoomTests`-style: five retargets 50 ms apart never produce a frame whose
  pebble moved more than the tween's own step.

### T6. Panel slide and rescue flight share a curve (impact low, effort XS)

- In `onChange(of: pw)`, pass `duration: AgentMapPanelMotion.duration` to `fly`, and give
  `CameraFlight` an ease-out matched to SwiftUI's `.easeOut` (or use the panel's curve), so the
  selection slides back into view with the panel edge, not after it.
- **Reduce Motion:** both instant already.

### T7. Minimap follows the map (impact low, effort S)

- Pass `cache.frame(zoom, at:)` and the flying camera to `AgentMapMinimap` inside a
  `TimelineView` paused unless a tween or flight runs (the overlay one at `:2061` is the
  pattern), and lerp its `bounds` between the tween's two ends so its own fit does not jump.

### R. Reduce Motion: dissolves instead of nothing (optional, effort S)

Today Reduce Motion turns every one of these into an instant swap, which is correct and safe.
Apple's guidance allows short opacity dissolves in place of movement. If the owner wants it:
under Reduce Motion, arrivals and leavers fade (0.15 s, opacity only, no position change) and
everything else stays instant. Implement as a `dissolve` mode on `PebbleMotion` (no layout
tween). Default: do not do this unless asked.

## Ranking

| Rank | Transition | Impact | Effort | Why this order |
|---|---|---|---|---|
| 1 | T1 auto-fit follows the layout | high | S | the jump the owner sees most; ~20 lines on `flyToFit`'s pattern |
| 2 | T2 leavers exit | high | M | the other half of "appear/leave"; finishes juancode-8f6n.3's tween |
| 3 | T5 bursts never snap | medium | S | dispatch bursts are the common multi-change case |
| 4 | T4 label fade at 30 % | medium | XS | trivial, every zoom gesture |
| 5 | T3 labels hold still | medium | S–M | verify first |
| 6 | T6 panel + flight curve | low | XS | polish |
| 7 | T7 minimap follows | low | S | only visible in Focus or with the minimap open |
| — | R Reduce Motion dissolves | owner's call | S | optional |

## How this fits the sibling work

- **juancode-m3mt.2 (zoom: layout fixed above 50 %, no zoom cap).** It moves the top of the
  compaction band from 80 % to 50 % (or equivalent). Nothing here depends on the value:
  `AgentMapLayoutCache.key(_:)` already collapses every zoom above `identityZoom` to one key,
  so a lower identity zoom just means fewer tween memo entries. Two asks for that ticket: keep
  diameters and pads continuous at the new threshold (a sampled-zoom test that no pebble moves
  more than a small epsilon per 1 % of zoom), and keep `CameraFlight`'s geometric zoom (it is
  cap-free already). T4's label ramp should be re-tuned if labels start showing at a different
  zoom. Land m3mt.2 before T1 so the fit bisection (`fit`, `:860`) is tested against the new
  band once.
- **juancode-m3mt.3 (organic cell walls, Neon).** Today walls are circles (hollows, grounds)
  that `interpolated` lerps. For organic walls to tween for free, the wall must be a pure
  function of the (already interpolated) layout: build it from the frame's pebble and hollow
  circles each frame. If that costs too much at 200+ sessions, store each wall as a radial
  profile r(θ) sampled at a fixed N angles around its centre, compute it at both tween ends,
  and lerp the samples (same N gives a 1:1 correspondence, so the morph never twists). A
  leaving hollow (T2) then shrinks its profile to 0; an entering one grows from 0, matching
  today's circle behaviour. Whichever the Neon proposal picks, ask it to state the per-frame
  wall cost so it can be budgeted against the 16 ms frame alongside the tween.

## Implementation tickets (not filed)

Each is one session; all under juancode-m3mt (Agents at work map round 3).

1. **Map: auto-fitted camera eases to the new fit on layout changes** (T1). AC: with no manual
   camera, adding and removing a session flies the fit over the tween's duration instead of
   snapping; window resize stays 1:1; Reduce Motion snaps; a test on the fit-change → flight
   decision (pure helper beside `CameraFlight.chain`). After juancode-m3mt.2 (zoom fixed above 50 %).
2. **Map: departing pebbles and hollows shrink out instead of vanishing** (T2). AC: leavers
   (departure, fold to shelf, filter, closed chain) are drawn mid-tween, shrinking and fading,
   folded ones toward their shelf chip; never hit-testable; gone at t = 1; Core tests in
   `PebbleLayoutTweenTests`; frame cost re-measured and stated in the commit.
3. **Map: layout tween retargets without the 3-deep snap** (T5). AC: the `shortcut:` at
   `startTween` is gone; five retargets 50 ms apart show no snap (test); closure depth bounded.
4. **Map: session labels fade in across 26–32 % zoom** (T4). AC: no hard pop while zooming;
   nothing drawn below 26 %. No test (presentation only, per the repo's test scope).
5. **Map: labels keep their placement through a layout tween** (T3). AC: placement computed
   once per tween target and translated; new pebbles' labels fade in; first a screen recording
   that shows the flicker exists, else close as not needed.
6. **Map: panel-open rescue flight uses the panel's duration and curve** (T6). Small.
7. **Map: minimap draws tween frames and the flying camera** (T7). AC: minimap dots and
   viewport move with the map; timeline paused when idle.

Ordering: 1 after juancode-m3mt.2; 2 before 5 (labels skip ghosts); 3 independent. Organic
walls (from juancode-m3mt.3) should land after 2 so leaving cells shrink with the same code.
