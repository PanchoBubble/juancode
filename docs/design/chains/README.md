# Chains in the sidebar

Ticket juancode-2nru. Designed in OpenPencil, document "assistant", page
"chains · sidebar noise", three frames:

- `chains-0-today.png`: frame "chains · 0 · Today (the problem)"
- `chains-A-quiet-tags.png`: frame "chains · A · Quiet tags"
- `chains-B-nested.png`: frame "chains · B · Work nested under the chain" (recommended)

This design is not approved yet. The owner reviews it before anything is built.

## The problem

- Every member row carries a filled chip in its chain's hue (`ChainBadge(tag:)`).
  `ChainPalette` lands most chains in similar warm tones, so different chains
  look alike.
- Chips repeat the row. An assistant chat named after its chain shows the name
  twice.
- Unnamed chains show a raw slug (`eb026dba`).
- A child row has no chip but its parent does, so membership looks inconsistent.
- A chip takes about 80 pt of a 300 pt row, so titles get cut short.
- Colour in the sidebar should mean state (green working, blue waiting). The
  chips compete with that.

## Options

- **A · Quiet tags (simplified).** Same layout. The tag loses its fill and hue
  and becomes grey text: a link glyph and the name.
  - The tag is dropped when it repeats the row: a chat titled after its chain,
    or a child whose parent carries the same chain.
  - No slugs. An unnamed chain shows its first member's title.
  - Hover a tag or a member row (or hold ⌥): that chain's rows get a faint band
    and the rest dim to 45%.
  - Cheap: a view change in `ChainBadge` plus the redundancy check.
  - Weakness: you can't see which rows belong together until you hover.
- **B · Work nested under the chain.** Inside a project, a chain is a row of its
  own, and its sessions hang under it on a grey guide line.
  - No member carries a tag, because sitting under the chain shows membership.
    Each member shows its role (impl, review, test) where the chip was.
  - Folded, a chain is one row: its name, one 5 pt status dot per running member,
    and tickets done/total. A blue "needs you" still shows when the chain is folded.
  - Sessions in no chain stay where they are.
  - The assistant chat that drives a chain shows a grey link and a running count
    in place of the coloured chip.
  - A chain that spans two projects appears under each, with only that project's
    members.
  - A chain with nothing running and every ticket closed sinks into
    "N more · idle and done".
  - Costs more: the sidebar needs a real grouping pass. Today it only nests
    parent and child sessions.

## Recommendation: B

- It removes the chips instead of toning them down. It also gives a folded,
  one-row-per-chain view, which is the "simplified" view.
- In panels with no room for grouping (PRs, beads, Linear), use A's quiet tag.
- Chain colours stay in the chain view, where they label a graph.

## Open questions

1. Should the folded chain row's dots cover every member, or only running ones?
2. Role labels need the loop role on each member. Is it on every chain
   member today, or only on loop-dispatched ones?
3. Should B's chains also nest under the assistant chat that drives them, rather
   than under the project? The mock keeps them under the project, where the
   checkout is.
