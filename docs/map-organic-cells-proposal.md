# Proposal: Organic Cell Math for Agent Clusters

**Ticket:** `juancode-m3mt.3` (Proposal: organic cell math for agent clusters)  
**Blocks:** `juancode-m3mt.4` (Design: organic cells at zoom out and zoom in)  
**Aligns with:** `juancode-m3mt.2` (pure camera zoom above 50%, no max-zoom cap), `juancode-m3mt.5` (map transitions & animations)  
**Status:** Design/math proposal (no app code changes)

> *"I'm thinking (min-max) but an o with many sub agents increases in size in respect to others, they are connected and contained but the cell walls adapt both to the size and shape of the cluster not perfect circle."*

---

## 1. Current Baseline & What Changes

Today (`PebbleLayout.swift`, `MapCompaction.swift`, `AgentMapShelf.swift`, `AgentMapView.swift`):

| Concept | Today | Proposed |
|---|---|---|
| Orchestrator (`o`) diameter | Fixed `d × √φ = 53.4 pt` regardless of fanout | Min-max logarithmic growth `D_o(n_eff) ∈ [52, 96] pt` |
| Worker (`w`) diameter | Fixed `d = 42.0 pt` | Unchanged `d = 42.0 pt` |
| Seat spiral radius `r_seat(k)` | `0.85 × d × √(k + φ)` (fixed inner offset; collides if `D_o > 74 pt`) | Core-aware Vogel spiral `√((R_o + r_w + g_0)² + (α d)² (k − 1))` |
| Cell wall ("hollow") | Rigid circle, Fibonacci sizes `5 → 129, 8 → 148, 13 → 174, 21 → 207 pt` | Organic `LogSumExp` SDF contour wrapping `o` + live seats (+ stem capsules); reservation tiers start at Fibonacci `1, 2, 3, 5, 8, 13, 21…` |
| Pure coordinator (`0` leaves, only sub-groups) | No hollow drawn (`size == 0`) | Snug nucleus cell (`R_o(n_eff) + 12 pt`) connected to daughter cells |
| Chain / sub-chain ground | `CGPath` boolean `union`/`subtracting` of circle discs + Prim MST fillets (`AgentMapScene.ground`) | Same pure-Swift `LogSumExp` SDF contour over constituent cells + dispatch-stem bridges (zero `CGPath` booleans) |
| Compaction & zoom-in | Compacts `18%…80%`; pebbles stop growing past `100%` | Compacts `18%…50%` (aligns with `juancode-m3mt.2`); pure camera magnification above `50%`, vector Bézier walls stay crisp at `400%+` |
| Hit testing | Circle distance for pebbles; `CGPath.contains` for grounds | Exact analytic `F(w) <= 0` SDF evaluation in `O(m)` after AABB reject |

What stays **invariant** (preserving `PebbleLayoutTests` & `AgentMapLowZoomTests`):
- Golden-angle bearings (`137.5°`, stem holds `0°` inside a group) and deterministic dispatch-order seat indices (`MapSeatStore`).
- Activity/status changes (`idle ↔ working ↔ needsYou`) **never** move pebbles or reshape walls.
- Adding a session between capacity tiers **never** pushes neighbouring chains; `Tidy` is still explicit-only.
- Folded shelf sessions (`MapShelf`) keep their reserved seats, do not inflate `D_o` or the cell wall, and return to their exact seats when expanded.

---

## 2. Sizing Formula (Min-Max Growth)

### 2.1 Effective Sub-Agent Count `n_eff`

An orchestrator `o` should grow for both its direct workers and the sub-orchestrators it coordinates, without letting a single deeply nested branch explode its size:

```
n_eff(o) = n_direct(o) + γ · n_indirect(o)        where γ = 0.35
```

- `n_direct(o)`: live (unfolded) direct children of `o` — both leaf workers and direct child groups / sub-chains.
- `n_indirect(o)`: live (unfolded) non-direct descendants anywhere under `o`.
- **Excluded:** folded shelf sessions (`MapShelf`) and empty archived `kept` seats contribute `0`, so cells size for live work (expanding a shelf smoothly tweens `n_eff` up).
- **Local stability:** `n_eff` is **not** normalized against the global max across the map. Spawning a 30-agent chain elsewhere never shrinks existing orchestrators; relative size contrast comes directly from the monotonic curve spanning `[1, 40]`.

### 2.2 Orchestrator Diameter `D_o` (World Points)

Clamp orchestrator diameter to `[D_min, D_max] = [52, 96] pt` (worker `d = 42 pt`), saturating at `N_sat = 40`:

```
u(n)   = clamp( ln(max(1, n)) / ln(N_sat),  0,  1 )      N_sat = 40, ln(40) ≈ 3.6889
D_o(n) = D_min + (D_max − D_min) · u(n)
       = 52 + 44 · u(n)                                   [world pt]
```

**Why logarithmic over `sqrt` or linear:**

Every **doubling** of `n_eff` adds a constant `+8.27 pt` to diameter (Weber-Fechner spacing). Real juancode clusters spend most of their life between 1 and 20 sub-agents, where `log` produces immediately legible hierarchy while saturating gracefully at `96 pt` (`2.29×` worker diameter, `5.22×` area):

| `n_eff` | Typical cluster | `D_o` (log, **recommended**) | `D_o` (sqrt alt) | `D_o` (linear alt) | `D_o / d` (log) | Area vs worker |
|---:|---|---:|---:|---:|---:|---:|
| 0–1 | 1-worker / folded lead | **52.0 pt** | 52.0 pt | 52.0 pt | 1.24× | 1.53× |
| 2 | Small pair | **60.3 pt** | 55.4 pt | 53.1 pt | 1.44× | 2.06× |
| 3 | Small team | **65.1 pt** | 58.0 pt | 54.3 pt | 1.55× | 2.40× |
| 5 | Standard chain | **71.2 pt** | 62.2 pt | 56.5 pt | 1.70× | 2.87× |
| 8 | Busy orchestrator | **76.8 pt** | 67.1 pt | 59.9 pt | 1.83× | 3.34× |
| 13 | Large epic lead | **82.6 pt** | 73.5 pt | 65.5 pt | 1.97× | 3.87× |
| 21 | Heavy coordinator | **88.3 pt** | 81.6 pt | 74.6 pt | 2.10× | 4.42× |
| 34 | Massive fanout | **94.1 pt** | 92.0 pt | 89.2 pt | 2.24× | 5.02× |
| ≥ 40 | Clamped max | **96.0 pt** | 96.0 pt | 96.0 pt | 2.29× | 5.22× |

*(If the design session `juancode-m3mt.4` wants a subtler ramp at `n = 2…5`, `u_blend = 0.7 · u_log + 0.3 · u_sqrt` is a single drop-in knob with the same `[52, 96] pt` endpoints.)*

### 2.3 Core-Aware Seat Spiral `r_seat(k, D_o)`

Today's `seatRadius(1) = 57.8 pt` would collide with a `96 pt` orchestrator (`R_o = 48 pt` + worker `r_w = 21 pt` = `69 pt > 57.8 pt`). Replacing the fixed inner constant with an **area-preserving core shift** keeps exact `10 pt` air between any orchestrator rim and seat 1 while collapsing to today's formula at `D_min`:

```
R_o          = D_o / 2
r_w          = d / 2 = 21.0 pt
g_0          = 10.0 pt                        // minimum rim-to-rim air to seat 1 (today: 10.06 pt)
α · d        = 0.85 · 42.0 = 35.7 pt          // (α d)² = 1274.49 pt² (unchanged from today)

r_seat(k, D_o) = √( (R_o + r_w + g_0)² + (α d)² · (k − 1) )       for k = 1, 2, 3, …
```

Spot-checks (compare today's fixed `57.8 / 91.8 / 110.7 / 136.5 / 169.8 pt`):

| `k` | At `D_o = 52 pt` (`n = 1`) | At `D_o = 71.2 pt` (`n = 5`) | At `D_o = 82.6 pt` (`n = 13`) | At `D_o = 96 pt` (`n ≥ 40`) |
|---:|---:|---:|---:|---:|
| 1 | 57.0 pt | 66.6 pt | 72.3 pt | 79.0 pt |
| 2 | 67.3 pt | 75.6 pt | 80.6 pt | 86.7 pt |
| 5 | 91.4 pt | 97.6 pt | 101.6 pt | 106.5 pt |
| 8 | 110.3 pt | 115.6 pt | 119.0 pt | 123.1 pt |
| 13 | 136.2 pt | 140.5 pt | 143.3 pt | 146.8 pt |
| 21 | 169.5 pt | 173.0 pt | 175.2 pt | 178.1 pt |

Properties:
- Because `r_seat(k)² − r_seat(k−1)² = 1274.49 pt²` is constant, asymptotic packing density is **identical** to today's Vogel spiral: minimum worker-to-worker distance is always `≥ 59 pt` (`≥ 17 pt` clear air) for every `k ≥ 1` and every `D_o ∈ [52, 96]`.
- When `n_eff` grows by 1 (e.g. `4 → 5`), `R_o` shifts by `+1.35 pt`, seat 1 eases radially along its fixed golden-angle bearing by `+1.35 pt`, seat 5 by `+0.9 pt`. `PebbleLayoutTween` eases this over `0.36 s` with zero angular drift.

### 2.4 Placement Reservation Tiers (Preventing Cross-Chain Shoving)

In `PebbleLayout`, we decouple **macro placement clearance** (used by `Builder.forbidden` so adding one worker does not shove neighbouring chains) from the **drawn organic wall**:

- Change `PebbleLayout.hollowSize` from minimum-5 Fibonacci (`5, 8, 13, 21…`) to **Fibonacci-from-1** (`0, 1, 2, 3, 5, 8, 13, 21, 34, 55…`):
  - `T = 0` (pure coordinator, 0 leaf seats): `R_reserve = R_o(n_eff) + p_solo + 4` (`p_solo = 12 pt`, so `42…64 pt`).
  - `T ≥ 1`: `R_reserve(T) = r_seat(T, D_o(max(T, n_eff))) + r_w + p_cell + 4`, where `p_cell = 16.0 pt` (`PebbleLayout.rim`) and `+4 pt` strictly bounds the smooth-union bulge (`≤ 3.2 pt`).
- Concrete reservation radii (`n_eff = T`):
  - `T = 1 → 98 pt`, `T = 2 → 112 pt`, `T = 3 → 122 pt` (vs today's bloated `129 pt` for a 1-worker hollow — 42% less reserved area for `T = 1`)
  - `T = 5 → 139 pt`, `T = 8 → 158 pt`, `T = 13 → 184 pt`, `T = 21 → 218 pt` (within `+10 pt` of today)
- **Guarantee:** Every drawn organic cell contour sits **strictly inside** `R_reserve(T)`. Two cell walls can never overlap, `Builder.forbidden` keeps its exact `O(H)` circle-ray interval math, and between tiers (`5→8`, `8→13`, `13→21`) adding a worker moves nobody outside the cell.

---

## 3. Organic Cell Wall Shape & Stability

### 3.1 Algorithm Choice: Compact-Tail `LogSumExp` Smooth-Union SDF

We evaluated three wall-derivation families:

| Candidate | Adapts to shape? | Concave waists / budding lobes? | Stability on add/remove | 250-session cost | Hit test |
|---|---|---|---|---|---|
| Padded convex hull of discs | Moderate (always convex) | No (straight tangents bridge waists) | Hull vertex snaps on arrival | ~0.2 ms | `O(h)` |
| `CGPath` disc-fillet closing (current `ground`) | Yes | Yes | MST edge flips on motion | ~8–15 ms (CGPath booleans) | `CGPath.contains` |
| **`LogSumExp` Smooth-Union SDF + Narrow-Band Marching Squares + Cubic Bézier** | **Yes (exact)** | **Yes (smooth organic necks)** | **C∞ continuous, weight-ramped budding** | **~0.5 ms** | **Analytic `O(m)` (~5 µs)** |

**Recommendation:** Use a **`LogSumExp` smooth-union signed distance field** (`OrganicContour` in `JuancodeCore`, zero CoreGraphics/SwiftUI dependency) for **both** cell walls and grounds.

Unlike classical `∑ (R/r)² ≥ 1` metaballs — which bloat uncontrollably when 15+ pebbles cluster together — a `LogSumExp` SDF blends only primitives within bandwidth `λ` of the local minimum distance:
- **1 member:** `0.0 pt` inflation (exact circle).
- **21 packed members (outer tip):** `≤ 3.0 pt` inflation (constant wall thickness around the entire cluster).
- **Between adjacent outer workers:** forms a gentle concave waist when spaced `> 2·p_cell`, or bridges seamlessly when closer.
- **Interior pockets between 3+ workers:** `F(x) < 0` automatically fills interior holes so the cell stays simply connected.

### 3.2 Exact Field Equation

Given a cell centered on orchestrator `o`, construct its primitive set `Q`:

1. **Orchestrator disc:** center `c_o`, radius `ρ_o = R_o + p_cell`, weight `w = 1.0`.
   - Distance: `d(x) = ‖x − c_o‖ − ρ_o`.
2. **Each live leaf worker `i`:**
   - **Worker disc:** center `c_i`, radius `ρ_w = r_w + p_cell`, weight `w_i ∈ (0, 1]`.
   - **Stem capsule (connectedness guarantee):** line segment `c_o → c_i`, radius `r_neck` (`10.0 pt` world, `5.0 pt` at 18% compact), weight `w_i`.
     - Distance: `d_seg(x) = distToSegment(x, c_o, c_i) − r_neck`.
     - When seats are dense, the worker discs enclose the thin capsule completely (zero bulge). When intermediate seats are folded onto the shelf leaving a lone outer worker at seat `k = 13`, the capsule grows a slim organic tendril so the cell is **mathematically guaranteed to stay one connected piece**.
3. **Each archived `kept` seat `j`** (un-Tidied):
   - Small disc `(c_j, 8 + p_cell / 2)` + thin stem capsule (`r_neck = 6 pt`), weight `0.65`, so kept rings stay gently pocketed inside the membrane rather than floating orphaned outside it.

Compute the numerically stable, overflow-free `LogSumExp` SDF with bandwidth `λ`:

```
d'_q(x) = d_q(x) − λ · ln(w_q)                        // skip primitives with w_q ≤ 1e-4
m(x)    = min_{q ∈ Q} d'_q(x)
F(x)    = m(x) − λ · ln( ∑_{q ∈ Q} exp( −(d'_q(x) − m(x)) / λ ) )
```

- **Interior:** `F(x) ≤ 0`. **Wall boundary:** `F(x) = 0`.
- **World-space parameters (`zoom ≥ identityZoom`):**
  - `p_cell = 16.0 pt` (`PebbleLayout.rim`; `12.0 pt` for a `T = 0` pure-coordinator nucleus)
  - `λ_cell = 12.0 pt` (creates `~16 pt` concave fillet radius between two tangent padded discs)
  - `r_neck = 10.0 pt`
- **Compact-space parameters (`zoom = 0.18`, screen pt):**
  - `p_cell_compact = 8.0 pt` (matches `MapCompaction.rim`)
  - `λ_cell_compact = 6.0 pt`
  - `r_neck_compact = 5.0 pt`
  - Linearly blended by `MapCompaction.weight(zoom)` between `0.18` and `identityZoom`.

### 3.3 How the Wall Stays Smooth and Stable as Members Come and Go

Notice the identity `w_q · exp(−d_q / λ) = exp(−(d_q − λ ln w_q) / λ)`:
- **Arrival (`w_i: 0 → 1` over `0.36 s` cubic ease-out, synced to `PebbleLayoutTween`):**
  At `w_i = 0.01`, the effective radius offset is `−12 · ln(100) = −55 pt`, so the newborn worker begins completely hidden inside the orchestrator's wall. As `w_i → 1` while the pebble glides from `c_o` to `c_i`, the cell membrane **buds outward continuously** to wrap it — zero sudden hull-vertex flips, zero popping.
- **Departure / Shelf Fold (`w_i: 1 → 0` over `0.36 s`):**
  The lobe smoothly retracts back into the remaining membrane.
- **Order-independence:** `F(x)` is completely permutation-invariant over `Q` — re-sorting children never changes a single pixel.

### 3.4 Contour Extraction → Crisp Vector `CGPath` (Infinite Zoom)

To turn `F(x) = 0` into a SwiftUI `Path` that remains silky-smooth even at `400%+` zoom (`juancode-m3mt.2`):

1. **Tight sampling AABB:** union of `(c_q ± (ρ_q + 2λ))` for all active `q ∈ Q`.
2. **2-level coarse-to-fine Marching Squares with Lipschitz culling:**
   - Coarse grid step `h_0 = 24 pt` (world) / `12 pt` (compact screen).
   - Because `|∇F(x)| ≤ 1` everywhere, any coarse cell center with `|F(c)| > 0.75 · h_0` is provably empty of the zero-contour and skipped immediately (~75% of cells culled).
   - Only boundary-band coarse cells subdivide `2×2` to `h_1 = 12 pt` (`6 pt` compact).
   - Inside `F(x)`, skip `exp()` for any primitive with `d'_q(x) − m(x) > 6λ` (`e⁻⁶ ≈ 0.0025`).
3. **1-step Newton projection onto `F = 0`:**
   For each interpolated edge vertex `p`, compute the analytic gradient `g = ∇F(p)` (weighted average of unit normals `∇d_q(p)` using the exact softmax weights already computed in `F(p)`!) and nudge `p ← p − (F(p) / ‖g‖²) · g`. This lands every vertex within **`< 0.05 pt`** of the true iso-curve.
4. **Chain + Simplify + Centripetal Catmull-Rom Cubic Bézier:**
   - Stitch edge segments into the outer closed loop (discarding any sub-pixel degenerate fragments).
   - Ramer-Douglas-Peucker simplification (`ε = 0.6 pt` world, `0.35 pt` compact) → typically **18–36 control vertices**.
   - Emit closed centripetal Catmull-Rom converted to cubic Bézier (`addCurve(to:control1:control2:)`).
   - Result: ~24–32 cubic Bézier segments per cell, `C¹`-smooth at any magnification.

### 3.5 Docking Chrome & Dispatch Stems on Organic Walls

Because the wall is no longer a circle of constant radius `R`, docking uses exact **6-step sphere-tracing** on `F(x)` (`p ← p + F(p) · dir`, guaranteed convergent since `|∇F| ≤ 1`):

- **Top rim (`RimTab`, `OriginAnchor`):** sphere-trace downward `(0, +1)` from `(c_o.x, worldBounds.minY − 1)` until `F(p) ≤ 0`. If the hit sits more than `0.30 · worldBounds.height` below `worldBounds.minY` (a valley between taller side lobes), dock at the topmost contour vertex `(x_top, y_top)` instead so tabs never sink into a notch.
- **Bottom rim (`ShelfChip`):** symmetric sphere-trace upward `(0, −1)` from `(c_o.x, worldBounds.maxY + 1)` (fallback: lowest contour vertex).
- **Dispatch `Stem` exit & entry:** sphere-trace inward along the ray between `c_parent` and `c_child` from outside each cell's AABB until `F_parent(p) ≤ 0` and `F_child(p) ≤ 0`. Every dispatch stem begins and ends **flush on the organic cell wall**.

---

## 4. Nesting, Chains & Grounds

### 4.1 Two-Membrane Nesting Hierarchy (Connected and Contained)

In juancode's dispatch tree, an orchestrator `O` has leaf workers (sitting **inside** `O`'s cell) and sub-orchestrators / nested sub-chains `S_1, S_2, …` (each with its own children). We keep sub-orchestrator cells **attached outside `O`'s cell wall inside a shared organic outer ground**, rather than inflating `O`'s own dark cell wall to swallow `S`'s entire spiral:

- **Why:** If a 9-worker sub-orchestrator sat physically inside `O`'s leaf spiral, `O`'s inner wall would balloon to `500+ pt` and a leaf starting to dispatch would shatter `O`'s seat stability. Placing `S` right outside `O`'s cell wall preserves `PebbleLayout`'s seat rule ("a leaf that starts dispatching keeps its seat and takes a group seat outside") while keeping both visually fused as one multi-chambered organism.
- **Visual layering (back to front):**
  1. **Project Territory frame** (only when multiple projects are shown; uses tight organic ground AABBs).
  2. **Root Chain Ground** (`isChain == true`): organic outer membrane wrapping `O`'s cell + all descendant cells `S`, `T` + dispatch-stem bridges. Fill `white @ 4.5%`, stroke `projectTint @ 30%` (or `white @ 8%` single-project), `1 pt` screen width.
  3. **Nested Sub-Chain / Sub-Group Ground** (`isChain == false`, painted outermost-first): tighter organic inner territory wrapping `S` + its own descendants `T`. Fill `white @ 3.5%`, stroke `white @ 7%` (subtle dashed `[4, 4]` for nested sub-chains to distinguish nesting depth at a glance).
  4. **Cell Walls (Hollows)**: each orchestrator `O`, `S`, `T` draws its own recessed organic cell (`#111112` fill, `white @ 8%` inner rim hairline `1 pt` screen width).
  5. **Dispatch Stems & Links**: leaf stems inside cells, group stems bridging wall-to-wall across the concave ground waist.
  6. **Pebbles**: orchestrators (`D_o(n_eff) ∈ [52, 96] pt`, wearing the neutral `#ECE9E3` outer lead ring + fork badge) and workers (`42 pt`).

### 4.2 Unified Ground SDF (Replaces `CGPath` Boolean `ground()`)

A `PebbleGround` uses the **exact same `OrganicContour` engine** with larger padding and bridge radius:

- **Primitives for a ground `G` with world pad `p_G` (`42 pt` root chain, `16 pt` nested sub-group):**
  - Every constituent cell's active member discs with radius `ρ_q + p_G` (or for a single-cell chain, simply evaluate the cell's own SDF at offset `p_G` — producing an exact concentric outer membrane!).
  - Every internal dispatch stem `c_parent → c_child` within `G` as a capsule with radius `r_bridge = 14.0 pt + p_G`.
- **Bandwidth:** `λ_ground = 20.0 pt` (root chain), `14.0 pt` (nested sub-group).
- **Result:** Adjacent cells inside a chain fuse smoothly through an organic concave neck; single-hollow chains get a uniform organic cushion; and `AgentMapScene.ground`'s brittle `Path.union` / `Path.subtracting` + Prim MST code is completely eliminated.
- **Unrelated chain separation:** retains today's `chainGap = 68 pt` in world space and `max(52 pt, 2 · bridge(zoom))` in compacted low-zoom space (`6d20227d`), so chains stay unmistakably one ground while separate chains never kiss.

---

## 5. Low-Zoom Compaction & Zoom-In Composition

Aligned with `juancode-m3mt.2` (`identityZoom = 0.50`, no max-zoom cap; works identically if `identityZoom = 0.80` temporarily):

| Zoom band | Behavior | Orchestrator `D_o` (screen) | Worker `d` (screen) | Cell wall (`p_cell`, `λ_cell`) |
|---|---|---|---|---|
| `< 18%` (below `compactZoom`) | Uniform `zoom / 0.18` scale of the `18%` compacted scene; below `12%` drop worker marks to state dots (`PebbleArt.dot`), keep organic cell silhouettes + `o` ring | `D_compact · (z / 0.18)` | `24 · (z / 0.18)` | Scaled from `18%` |
| `18%` (`compactZoom`) | Full compaction: workers pack onto golden-angle rings (`pebbleGap = 4 pt`), chains stay one ground (`bridge`), unrelated chains `≥ 52 pt` apart | **`26…48 pt`** (`26 + 22·u(n_eff)`) | **`21 pt`** (`markTier` readable) | `p = 8 pt`, `λ = 6 pt`, `r_neck = 5 pt` |
| `18% … 50%` (compaction ramp) | Smooth Hermite `w(z)` blends packed seats → world seats; `Plan` continuation keyframes (16 steps at `0.02`) prevent bifurcation flips; `carry()` keeps point under cursor pinned | Constant **`26…48 pt`** (strictly non-decreasing across all zoom!) | Constant **`21 pt`** (strictly non-decreasing!) | Constant **`p = 8 pt`, `λ = 6 pt`** (zero seam at `50%`!) |
| **`50%` (`identityZoom`)** | **Exact world geometry × `0.50`** — compaction ends cleanly with zero discontinuity | **`26…48 pt`** (`[52, 96] × 0.50`) | **`21 pt`** (`42 × 0.50`, above `16 pt` mark tier) | `p = 8 pt`, `λ = 6 pt` (`16, 12 × 0.50`) |
| `50% … 100%` | Pure camera magnification (`world × zoom`), zero layout shifts | `26…48` → **`52…96 pt`** | `21` → **`42 pt`** | Exact world Bézier path × `zoom`; stroke stays **`1 pt` screen** |
| `100% … 400%+` (uncapped zoom-in) | Pure camera magnification into the cluster; labels + seat numbers + context `%` appear from `125%`; live tool pills inside cell | `52…96` → `208…384+ pt` | `42` → `168+ pt` | Vector Bézier curve stays crisp; stroke stays **`1 pt` screen** |

*Why `21 pt` / `[26, 48] pt` at `18%`:* Setting compact floors to exact `world × 0.50` guarantees that zooming in **never shrinks a pebble**, and keeps `p_cell = 8 pt`, `λ_cell = 6 pt` completely continuous across `18% → 50% → ∞` with zero slope kink at `50%`. *(If `juancode-m3mt.4` wants bolder overview silhouettes at `18%`—e.g. `24 pt` worker, `[32, 56] pt` lead—`MapCompaction.diameter` supports easing down across `18%…50%`, or keeping `identityZoom = 0.80` uses `34 pt` worker / `[42, 77] pt` lead.)*

### Anisotropic Packing in `MapCompaction`

Today `MapCompaction` models each hollow as a single circle centered on `c_o`. For elongated 1–3 worker organic cells (teardrops / peanuts), using the **tight bounding circle around the cell's actual centroid `(c_mid, R_tight)`** inside `MapCompaction.Plan` (while carrying `c_o` by the same translation) lets small capsules pack 25–35% tighter at `18%` without circular dead space, while keeping `Plan`'s fast circle-circle Gauss–Seidel relaxation unchanged.

---

## 6. Hit Testing

Hit order (front to back, world point `w = camera.toWorld(screenPoint)`):

1. **Docked chrome** (`shelfRects`: shelf chips, `+ Task`, rim tabs, territory badges) — screen `CGRect`.
2. **Pebbles** (orchestrators & workers):
   - Radius `r_hit = max(p.screenDiameter(cam) / 2, 12) / cam.zoom`.
   - Large orchestrators automatically get their full `D_o / 2` hit target.
   - Nearest center wins if two `12 pt` min-hit halos overlap at ultra-low zoom.
3. **Organic Cell Wall (Hollow)** *(new, for cell selection / right-click context menu)*:
   - Reverse paint order (deepest sub-orchestrator first).
   - Fast reject: `cell.worldBounds.contains(w)`.
   - Exact test: `cell.sdf.evaluate(w) <= 0`.
4. **Organic Ground (`chainHit`)**:
   - Reverse paint order (innermost nested sub-chain first).
   - Fast reject: `ground.worldBounds.contains(w)`.
   - Exact test: `ground.sdf.evaluate(w) <= 0`.
5. **Empty canvas**: tuck open session / clear focus / double-click opens work composer in clicked territory.

No `CGPath.contains` is ever invoked on hover or tap — hit testing is pure arithmetic in `JuancodeCore`.

---

## 7. Performance & Cost at 200+ Sessions

Target benchmark: **250 sessions** (~10 chains, ~25 hollows averaging 10 live members, ~20 bare solos — matching `bigTree()` at 292 sessions in `PebbleLayoutTests.swift`).

| Operation | Frequency | Complexity | Estimated time (M-series) | Notes |
|---|---|---|---:|---|
| `n_eff` & `D_o` tree pass | Tree change only | `O(N)` | **0.01 ms** | Single bottom-up pass |
| `PebbleLayout.layout` | Tree change only | `O(N + H²)` | **0.05 ms** | Tiered circles keep exact `forbidden()` |
| Cell wall `OrganicContour.build` (25 hollows) | Tree change only | `O(H · G_band · m)` | **0.50 ms** | `~300` SDF evals/hollow after Lipschitz culling + `6λ` exp cutoff |
| Chain ground `OrganicContour.build` (10 chains) | Tree change only | `O(C · G_band · m_c)` | **0.60 ms** | Coarse `36 pt` → fine `18 pt` grid; replaces CGPath booleans |
| **Total cold structural rebuild** | **Structural change** | — | **~1.16 ms** | Activity/status changes cost **0.00 ms** |
| Pan / Zoom (`≥ 50%`) | 60–120 Hz | `O(H_vis + N_vis)` | **0.20 ms** | `path.applying(world)` only; **0.00 ms** contour work |
| Compaction Zoom (`18%…50%`) | Pinch/scroll | Cached LRU (`0.01` zoom bucket) | **0.00 ms** hit / **1.16 ms** miss | 16 keyframes (half of today's 31) |
| Layout Tween (`0.36 s` @ 60fps) | Only on add/remove/fold | **Incremental per-cell cache** | **0.05–0.12 ms / frame** | Rigidly translated cells reuse cached `Path` + translation; only 1–2 mutated cells re-extract |
| Hover / Tap hit test | 60–120 Hz | `O(H + C)` AABB + `O(m)` SDF | **< 0.005 ms** | 1–2 cells pass AABB; ~15 float ops |

### Memory & Stress Ceiling (500–1,000 Sessions)

- **Memory:** ~25 cells + 10 grounds × ~28 cubic Béziers × 48 B ≈ **47 KB** per scene (~2.2 MB for a 48-entry compacted cache).
- **Large-cell guard (`m > 36` live workers in one hollow):** Interior spiral seats (`k ≤ n − 24`) never influence the outer zero-contour (`d_q − m > 6λ`). When a single hollow exceeds 36 live workers, restrict the SDF contour sum to `o` + the outermost 24 live seats (or convex-hull boundary seats + their 1-ring neighbours). Hit testing checks `dist(w, c_o) <= R_inner_core` in `O(1)` before evaluating the boundary SDF. This caps per-hollow cost at **`O(1)`** even for a 100-worker mega-orchestrator.

---

## 8. Visual Sketches

### 8.1 Size & Shape Progression (World Units, `100%` Zoom)

```
  n=0 (coordinator)     n=1 (pair)           n=3 (small team)       n=8 (busy cluster)
   D_o = 52 pt          D_o = 52 pt           D_o = 65 pt             D_o = 77 pt
  ┌───────────┐      ╭───────────────╮      ╭───────────────╮      ╭─────────────────────╮
  │   ╭───╮   │     ╱  ╭───╮         ╲    ╱       ╭──╮      ╲    ╱    ╭──╮        ╭──╮    ╲
  │   │ o │   │    │   │ o │───(w1)   │  │   (w2)─│  │       │  │ (w5)╰──╯  ╭────╮╰──╯(w2) │
  │   ╰───╯   │     ╲  ╰───╯         ╱    ╲    ╲  ╰──╯       │  │      ╭──╮ │    │         │
  └───────────┘      ╰───────────────╯     ╲    ╭────╮──(w1)╱   │ (w8)─│  │─│  O │──(w1)   │
  snug nucleus         tapered egg          ╲   │ o  │     ╱    │      ╰──╯ │    │  ╭──╮   │
  (r ≈ 38 pt)         (~136 × 84 pt)         ╲  ╰────╯(w3)╱      ╲  (w3)    ╰────╯  │w4│  ╱
                                              ╰──────────╯        ╲     (w6)   (w7) ╰──╯ ╱
                                              organic trefoil      ╰────────────────────╯
                                              (~155 × 140 pt)       organic cushion
                                                                    (~255 × 240 pt)
```

### 8.2 Zoom-Out Overview (`25%` Zoom — Compacted Field)

```
  ┌─ [Relay recovery · ● 9  ◯ 1] [+ Task] ───────────────────────┐
  │                                                               │
  │      ╭──────────────────────────╮                             │
  │    ╱   ╭────────────────────╮    ╲      ╭──────────────╮      │   [Search · ● 3] [+ Task]
  │   │   ╱  (w)  ╭──────╮  (w)  ╲    ╲____╱  ╭──────────╮  ╲     │      ╭───────────────╮
  │   │  │ (w)───│  O   │───(w)   │====neck==│  ╭────╮   │   │    │    ╱  ╭───────────╮   ╲
  │   │  │   (w) ╰──────╯ (w) (w) │    ╱‾‾‾‾╲ │ (w)│o │(w)│  │    │   │  │  ╭────╮    │    │
  │   │   ╲   (w)   (w)   (w)    ╱    ╱      ╲│ ╰────╯   │  ╱     │   │  │  │ o  │─(w)│    │
  │   │    ╰────────────────────╯    ╱        ╰──────────╯ ╱      │   │  │  ╰────╯(w) │    │
  │    ╲     [✓ 4 finished · Show]  ╱         ↳ PR watch  ╱       │    ╲  ╰───────────╯   ╱
  │     ╰──────────────────────────╯──────────╰──────────╯        │     ╰───────────────╯
  │        Relay lead: D_o = 41 pt            PR lead: 33 pt      │        Search: 34 pt
  │        (n_eff = 13.05 → biggest)          (attached daughter  │
  └──────────────────────────────────────────  in shared ground) ─┘
                          ▲
                    ≥ 52 pt chainGap (ground-to-ground)
                          ▼
        [Fix · ● 1] [+ Task]
          ╭───────────────╮
         ╱ ╭───────────╮   ╲               (solo1)     (solo2)
        │ │ ╭───╮       │   │               21 pt       21 pt
        │ │ │ o │──(w1) │   │             bare pebbles (no cell wall)
        │ │ ╰───╯       │   │
         ╲ ╰───────────╯   ╱
          ╰───────────────╯
           Fix: D_o = 26 pt
           tapered capsule
```

### 8.3 Zoom-In Detail (`150%` Zoom — Pure Magnification into `Relay` + `PR watch`)

```
                    [Relay recovery · ● 9  ◯ 1] [+ Task]
   ═══════════════════╤═══════════════════════════════════════════════════════════
   chain ground       │  (outer organic wall, pad = 42 pt world = 63 pt screen,
   (white @ 4.5%)     │   stroke 1 pt screen, project-tinted @ 30%)
                      ▼
               ╭──────────────────────────────────────────╮
             ╱                                              ╲          concave ground waist
           ╱    05 (w)                   02 (w)               ╲        (λ_ground = 20 pt world)
          │     [▓▓▓░░] 62%              [▓▓▓▓░] 81%           ╲──────────────╮
          │     Fix parser               Retry tests            ╲              ╲
          │          ╲                     ╱                     ╲   ╭──────────────────╮
          │           ╲   ╭───────────╮   ╱        group stem     ╲ ╱   ↳ PR watch       ╲
          │            ╲ ╱   ╭─────╮   ╲ ╱      (flush on walls)   ╳                      ╲
          │     08 (w)──│   ╱  [Y]  ╲   │─────────────────────────►│   ╭────╮      01 (w)  │
          │     Queue   │  │ Claude  │  │───01 (w)                 │  │  o  │─────Check CI │
          │     [▓▓░░]   ╲  ╲  (●)  ╱  ╱    Core loop              │  │65pt │     [▓░░░]   │
          │               ╲  ╰─────╯  ╱     [▓▓▓▓▓] 91%            │   ╰────╯╲             │
          │                ╰─────────╯                             │     │    02 (w)       │
          │            Relay lead · 83 pt world                    │   03 (w)  Review      │
          │             (= 124 pt @ 150% zoom)                     │   Merge               │
          │                                                        ╲                      ╱
          │     03 (w)           04 (w)                             ╰────────────────────╯
           ╲    Docs             Benchmarks                       nested sub-chain ground
            ╲                                                     (white @ 3.5%, dashed 1 pt)
             ╰──────────────────┬─────────────────────────╯
                                ▼
                     [✓ 4 finished · • • • • · Show]
              cell wall: #111112 fill, white @ 8% 1 pt stroke
```

### 8.4 Smooth Budding Tween (`t = 0.0 → 0.5 → 1.0`, `0.36 s` Cubic Ease-Out)

```
     t = 0.00 (w_new = 0.0)        t = 0.50 (w_new = 0.875)       t = 1.00 (w_new = 1.0)
     ╭─────────────╮               ╭─────────────────╮            ╭───────────────────╮
    │  ╭───╮        │             │  ╭────╮           ╲          │  ╭────╮             ╲
    │  │ o │──(w1)  │     ───►    │  │ o  │──(w1)  (w2)│   ───►  │  │ o  │──(w1)   (w2) │
    │  ╰───╯        │             │  ╰────╯           ╱          │  ╰────╯             ╱
     ╰─────────────╯               ╰─────────────────╯            ╰───────────────────╯
     D_o = 52 pt                   D_o eases → 59 pt              D_o = 60.3 pt
     new pebble starts at c_o      membrane buds smoothly         settled in seat 2
```

---

## 9. Concrete Parameter Sheet for Design (`juancode-m3mt.4`, revised by `juancode-m3mt.23`)

**Rev 2 (`juancode-m3mt.23`, drawn in `designs/agents-at-work-organic-cells.fig`).** This sheet supersedes the sizes in sections 2, 4.2 and 5 where they differ. What changed and why:

- **A little larger (owner):** worker `d` 42 → **44 pt**, `D_o` range `[52, 96]` → **`[56, 112]` pt** (`D_max` +16). Same log curve and `N_sat = 40`.
- **Ground cushion halved:** `p_ground` 42 → **28 pt**, `λ_ground` 20 → **16**, `r_bridge` 56 → **42** (`14 + p_ground`). Drawn grounds were larger than section 8's table (Relay `633 × 402` vs `540 × 360`); 28 pt keeps a chain one shape at a pebble-radius of cushion and saves the room the owner asked for.
- **No seam at 50%:** every compact (`18%…50%`) value is now **exactly world × 0.5**, grounds included (was `13.4 / 10 / 19` vs `21 / 10 / 28` at 50%).
- **One compact worker size:** **22 pt** at `18%…50%` (world × 0.5); below 18% the whole compacted scene scales by `z / 0.18`, so there is no separate 24 pt figure.
- **Label room at 150%:** seats are 62 pt apart (18 pt air) in world, 27 pt at 150%: one text line. Up close a worker shows its seat number above-left, the context hairline with its % beside it, and **one** title line placed by `MapLabelPlacer` (below, above, right, left; shortened, else dropped). The second (role) line stays for dispatchers.
- **Orchestrator name at every zoom:** each chain header is a two-line card docked just above its ground's top rim over the lead: chain name + live counts, then the lead's provider mark + `cellName` ("lead · Relay recovery plan"). A daughter cell gets the same card ("↳ PR watch" / "watcher · PR #412 checks"). Cards slide sideways only to clear each other. (Today a chain's own hollow is named only by its header, and hollow names wait for `hollowNameZoom = 0.45`.)
- **Packing, tight but never touching:** see the last rows of the table.

All colors reuse existing `AgentMapStyle` tokens (`AgentMapView.swift:62–99`); pebbles are `PebbleArt.draw` unchanged (provider mark, state ring, state badge, lead ring, fork badge, context hairline).

| Token / Parameter | Value | Scope |
|---|---|---|
| Canvas background | `#1B1B1C` (`rgb(0.106, 0.106, 0.110)`) | Canvas |
| Cell fill (hollow) | `#111112` (`rgb(0.067, 0.067, 0.071)`) | Every organic cell wall |
| Cell wall stroke | `white @ 8%`, `1.0 pt` screen (never scales with zoom) | Every organic cell wall |
| Chain ground fill / stroke | `white @ 4.5%` / `projectTint @ 30%` (else `white @ 7%`), `1.0 pt` screen | Root chain ground |
| Sub-chain ground fill / stroke | `white @ 3.5%` / `white @ 7%` dashed `[4, 4]`, `1.0 pt` screen | Nested sub-chain ground |
| Focused chain ping stroke | `#ECE9E3 @ 55%`, `1.5 pt` screen | Focused chain ground |
| Worker diameter `d` | **`44.0 pt`** world (**`22.0 pt`** across `18%…50%`; × `z / 0.18` below 18%) | Leaf sessions |
| Orchestrator diameter `D_o` | **`56 + 56 · clamp(ln(max(1, n_eff)) / ln(40), 0, 1)`** world (**`[56, 112] pt`**; `[28, 56] pt` across `18%…50%`) | Dispatchers / leads |
| Orchestrator lead ring | `#ECE9E3 @ 60%`, offset `+max(2, D_o · 0.1)`, width `max(0.8, D_o · 0.025)` (as `PebbleArt`) | Drawn outside `D_o` |
| Seat spiral `r_seat(k, D_o)` | **`√((D_o/2 + 32)² + 37.4² · (k − 1))`** at `k · 137.5°` (stem = `0°`); `32 = r_w + g_0`, `37.4 = 0.85 · d` | Direct leaf seats |
| Compact seats (18%…50%) | Each worker takes the **free spot nearest the lead**, **3 pt** from every pebble and clear of the lead ring and fork badge; ties go to the smaller angle from the stem, so seat `k` never moves when `k + 1` arrives (replaces the compact Vogel spiral; Epic cell `192 → 169 pt` wide at 25%). The world spiral keeps its 18 pt air for labels up close. | `MapCompaction` |
| Reservation `R_reserve(T)` | `r_seat(T, D_o(T)) + 22 + 16 + 4`: wall stays ≥ 2.8 pt inside for `T = 1…21` (checked) | `Builder.forbidden` |
| Cell wall SDF pad & blend | `p_cell = 16 pt`, `λ_cell = 12 pt`, `r_neck = 10 pt` (world); `8 / 6 / 5 pt` (@ `18%…50%`) | `OrganicContour` |
| Chain ground SDF pad & blend | **`p_ground = 28 pt`, `λ_ground = 16 pt`, `r_bridge = 42 pt`** (world); **`14 / 8 / 21 pt`** (@ `18%…50%`) | Root chain ground |
| Sub-group ground pad & blend | `p_sub = 16 pt`, `λ_sub = 14 pt`, `r_bridge = 30 pt` (world); `8 / 7 / 15 pt` (@ `18%…50%`) | Nested sub-group ground |
| Daughter cell gap | **`24 pt`** world wall-to-wall (`12 pt` compact): the daughter is pushed out along its group bearing until its cell wall is exactly this far from the parent's | Inside one chain |
| Chain gap | **`32 pt`** world wall-to-wall on the actual ground contours (`16 pt` screen at 50% and in the compact band; was `chainGap = 68` / `52`) | Between chains |
| Packing rule | Largest ground first at the centre; each next chain (header card included) slides in from every bearing in 4° steps until it would come within the chain gap of a placed ground or card; the spot nearest the centre wins, distance weighted to the viewport's aspect (16:10). Solos pack last as one row. Growing chains push their neighbours out by the overlap (tweened); nothing is pulled back in until Tidy. | `PebbleLayout` / `MapCompaction` |
| Header card | `#29292B`, `white @ 10%` edge, radius 9, 38 pt tall: 12 pt semibold name + counts, then 10 pt provider mark + 11 pt `cellName` @ 78%; `+ Task` pill beside it | Chains and daughter cells |
| Compaction range | `compactZoom = 0.18`, `identityZoom = 0.50`, pure zoom above `50%` | Aligns with `juancode-m3mt.2` |
| Tween duration & curve | `0.36 s` cubic ease-out (`1 − (1−t)³`), member weight `w: 0 ↔ 1` | Matches `PebbleLayoutTween` |

### Worked Reference Clusters (for `.fig` Artboards)

Measured from the drawn contours (rev 2 parameters); "cell" and "ground" are bounding boxes in world pt.

| Cluster | Live members | `n_eff` | `D_o` @ 100% | `D_o` @ 18%–50% | Cell bbox @ 100% | Ground bbox @ 100% | Shape read |
|---|---|---:|---:|---:|---|---|---|
| **Solo** | 1 unchained | — | 44 pt (worker) | 22 pt | `44 × 44 pt` | — | Bare pebble, no wall |
| **Fix** (tiny) | `o` + 1 worker | 1.00 | 56.0 pt | 28.0 pt | `125 × 128 pt` | `185 × 189 pt` | Tapered capsule / egg |
| **Search** (small) | `o` + 4 workers | 4.00 | 77.0 pt | 38.5 pt | `228 × 226 pt` | `289 × 287 pt` | Organic clover / wedge |
| **PR watch** (sub-chain) | `o` + 3 workers | 3.00 | 72.7 pt | 36.3 pt | `224 × 181 pt` | `285 × 243 pt` | Attached daughter lobe |
| **Relay** (large + nested) | `o` + 11 workers + `PR watch` (`o` + 3) | 13.05 | 95.0 pt | 47.5 pt | `339 × 320 pt` | `603 × 382 pt` (with `PR watch`) | Dominant hub + budded chamber |
| **Epic** (largest) | `o` + 21 workers | 21.00 | 102.2 pt | 51.1 pt | `419 × 435 pt` | `481 × 497 pt` | Round cushion |

---

## 10. Architectural Touchpoints (for Future Implementation After Design)

No app code is changed by this proposal. When implementation begins (after `juancode-m3mt.4` design sign-off), the change maps cleanly onto existing layers:

1. **`JuancodeCore/OrganicContour.swift` (new, pure Swift):** `OrganicSDF` (LogSumExp discs + capsules, analytic `evaluate` & `gradient`, 6-step sphere-trace rim/ray queries) + `OrganicContour` (2-level Marching Squares, Newton projection, RDP + centripetal Catmull-Rom cubic Bézier control points) + unit tests.
2. **`JuancodeCore/PebbleLayout.swift`:** add `n_eff` / `D_o(n_eff)`, core-aware `seatRadius(k, dispatcherDiameter:)`, Fibonacci-from-1 reservation tiers, and store `PebblePlacement.diameter = D_o` on group pebbles; emit `visible: true` nucleus hollow for `T = 0` pure coordinators.
3. **`JuancodeCore/MapCompaction.swift`:** scale compacted lead floors proportionally to `D_o(n_eff)`, pack using anisotropic cluster centroid bounds, align `identityZoom` with `juancode-m3mt.2`.
4. **`JuancodeCore/PebbleLayoutTween.swift`:** carry per-member birth/fade weights `w ∈ [0, 1]` and per-hollow geometry hash for rigid-translation contour caching.
5. **`JuancodeApp/AgentMapView.swift` & `AgentMapSceneChrome.swift`:** render `OrganicContour` cubic Béziers for hollows and grounds (deleting `AgentMapScene.ground` CGPath booleans), dock `RimTab` / `ShelfChip` / `Stem` endpoints via SDF sphere-trace, switch `chainHit` and cell hit-testing to `sdf.evaluate(w) <= 0`.
