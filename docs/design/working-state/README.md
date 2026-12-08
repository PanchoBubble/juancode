# Sidebar "working" state

Ticket juancode-1nrs. Designed in OpenPencil, document "assistant", page
"1nrs · working state", three frames:

- `1nrs-A-spinning-status-dot.png`: frame "1nrs · A · Spinning status dot" (recommended)
- `1nrs-B-title-shimmer.png`: frame "1nrs · B · Title shimmer"
- `1nrs-C-activity-hairline.png`: frame "1nrs · C · Activity hairline"

This design is not approved yet. The owner reviews it before anything is built.

Each frame has four columns:

1. The working state in the sidebar, next to waiting, idle and done. The column
   also shows a selected row, a nested (chain child) row, a parent with folded
   working children, the "N more" row and collapsed project headers.
2. The same rows with Reduce Motion on.
3. One motion period, shown as four phases, plus the motion spec.
4. Ten working rows at once.

Today `AgentWorkPulse` scales the provider tile by 8%. Every option removes that
pulse. The tile stays still, because it identifies the provider, not the state.

## Options

- **A · Spinning status dot.** While the agent works, the 6 pt green dot becomes
  a 10 pt ring with a green arc that orbits it.
  - It sits in the slot that already means "state", so there is one place to look.
  - Rotation is the most widely understood "busy" cue.
  - The status slot becomes 10 pt wide in every state. Dots stay 6 pt and centred,
    so switching state never moves the title or the context %.
- **B · Title shimmer.** A soft band sweeps across the title, like Claude Code's
  "thinking" text.
  - It moves the largest area, so it is the easiest to notice from a distance.
  - But it moves where you are reading.
  - It is weak on short titles.
  - On a selected row, where the title is already white, the band nearly
    disappears.
  - A still image undersells it.
- **C · Activity hairline.** An indeterminate progress hairline runs under the
  row: a short segment slides along a faint green track.
  - It says "in progress" literally and stays calm.
  - But ten working rows become ten striped lines.
  - It competes with the selection fill and the chain guides.
  - At 1.5 pt it is easy to miss.

## Recommendation: A

- It puts the signal where the eye already looks for state, and only there.
- It is unmistakable at a glance and cheap to draw (a 10×10 pt glyph).
- The rows stay readable.
- Ten in-phase spinners read as one rhythm.
- The Reduce Motion fallback, a ring with a centre dot, is still distinct from
  the plain waiting and idle dots.

B is the loudest, but it fights the title. C is the calmest, but it adds a line
under every working row.

## Motion spec (A)

- **What moves:** a 110° arc of #32D74B on a 10 pt ring, 2 pt thick. The track
  is the same green at 22%. Only the arc rotates. The row, the tile and the
  text don't move.
- **Period:** 1.2 s per turn, linear. Constant speed is deliberate: an eased
  spinner looks like it stalls.
- **Sync:** every row reads one shared clock, the way `AgentWorkMotion` already
  does with `timeIntervalSinceReferenceDate`. So all arcs point the same way and
  ten rows move as one.
- **Cost:** a TimelineView at 30 fps, only while working, the window is active
  and Reduce Motion is off. That is the existing `AgentWorkMotion` gate.
- **Reduce Motion, or an inactive window:** a solid 10 pt ring with a 4 pt
  centre dot, and no rotation.
- **Layout:** the status slot is a fixed 10 pt in every state.

The other options' specs are in their frames (column 3):

- B: a 1.6 s sweep, ease-in-out, then 1.0 s of rest. With Reduce Motion the
  title turns #F2F2F7.
- C: a 1.4 s slide, ease-in-out, then 0.4 s of rest. With Reduce Motion the
  hairline shows at 50% green.

## Where else it shows

- **Collapsed project header:** the active count gets the working mark (a mini
  8 pt spinner) when any of the project's sessions is working.
- **A parent whose working children are folded** ("› N"): the count turns green.
- **"N more · idle and done":** it never holds a working row, so it shows no
  indicator.

## Open questions

1. Is 10 pt big enough? 12 pt would still fit the 26 pt row, but it widens the
   slot by 2 more pt.
2. Should the collapsed project header carry the spinner, or just a green dot?
   With many projects collapsed, that could be several spinners outside the rows.
3. Should the "› N" fold count be green when folded children are working, or stay
   grey, since the parent's own status already moves?
4. Should a working row with a pending tool approval show waiting (blue) instead?
   That depends on how the daemon reports the state, not on this design.
5. The "assistant" OpenPencil document has never been saved to a file. The MCP
   save only allows paths inside this repo's worktree, so the document lives only
   in the open app tab.
