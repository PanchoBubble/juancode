# PRs panel: sort, last updated, refresh

Ticket juancode-bgji. Designed in OpenPencil, document "assistant", page
"PRs · sort + freshness", one frame with four states:

- `pr-sort-freshness-A-D.png`: A default (grouped), B sort menu open,
  C recently updated (flat), D freshness states.

Not approved yet. The owner reviews it before anything is built.

## Decisions

1. **One thin bar under the URL field.** The sort menu sits on the left. On the right are
   the age of the last fetch and a refresh button. Nothing else in the panel moves.
2. **Sort is a pull-down, not more chips.** The chips already filter (All, Mine, Review,
   Needs you), and a second row of chips would read as more filters. The orders:
   - **Needs you** (default): today's grouped sections, unchanged.
   - **Recently updated**: GitHub `updatedAt`, newest first.
   - **Recently opened**: `createdAt`, newest first.
   - **Most unresolved threads**.
   - **CI failing first** (added, juancode-5ne5): failing checks, then pending, then
     passing or none; ties by most recently updated.

   ⌘1–⌘5 pick one while the panel has focus. The choice is remembered app-wide, not per
   filter chip.
3. **Any order except Needs you is one flat list.** Each row ends with a relative time
   (4m, 2h, 1d). Times under an hour are a little brighter. Decision cards still pin on
   top, because a stopped agent outranks any sort.
4. **Last updated** shows the age of the last good fetch (`viewerPrsFetchedAt`). Hover it
   to see the exact time, the row count and the refresh cadence (5 min while the app is
   in front, 20 min in the background).
5. **Refresh** calls `refreshViewerPrs(force: true)`, which already has a 5 s floor. ⌘R
   does the same. While it runs, the icon becomes the spinning arc, the label reads
   "Refreshing…", and the list stays on screen.
6. **Stale and failed:**
   - Stale: the last fetch is over 10 min old (two intervals, e.g. after sleep). The age
     turns orange.
   - Failed: the last good list stays, as `refreshViewerPrs` already keeps it. The age
     and the reason show in orange ("6m ago · GitHub didn't answer"), and the button
     retries.

## What it needs

- `updatedAt` and `createdAt` on `PullRequest`. Neither is fetched today. Both come from
  the same `gh` search, so no extra round trip.

## Open questions

1. Should the times in C show on every sort, or only on the time-based ones?
2. Is "Most unresolved threads" useful, or should it be "CI failing first"? Answered 2026-12-09: keep both.
3. The OpenPencil document "assistant" is still unsaved; the frame lives in the open tab.
