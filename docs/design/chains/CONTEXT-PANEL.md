# Chains as a workspace: context panel, pin, brief, new session

Designed in OpenPencil, document "assistant", page "chains · context panel, pin,
brief, new session". Not approved yet; no implementation tickets.

- `ctx-A-session-panel.png`: A · working in a session, its chain beside it (recommended)
- `ctx-B-new-session.png`: B · new session in chain, and what the agent receives
- `ctx-C-pin-brief.png`: C · chain menu, brief and shared-context editor
- `ctx-D-no-chain.png`: D · session in no chain; starting a chain
- `ctx-A2-panel-revised.png`: **A v2 · the approved direction**, revised from the owner's
  comments of 2026-12-09, in four fold states
- `ctx-B2-D2-new-session.png`: B v2 (new session from a chain) and D v2 (no chain)

## Owner review, 2026-12-09

The owner approved A, asked for the chain info to be foldable, and left these comments.
A v2 / B v2 / D v2 apply them; the sections below them describe v1 and are kept for history.

- Progress bar and done count dropped: a chain is not linear. The chain's tickets
  and their status take their place (in progress / ready / blocked with its blockers /
  N done folded); the ticket this session works is highlighted.
- Sessions simplified for big chains: only this session, "N above" (the path to the
  orchestrator, expandable), "N below" (what it dispatched or handed off to), and
  "N more in the chain" with Graph.
- Notes and shared context merged into one feed of **cards**. A card has its author,
  role and time, a kind tag (note, handoff, context, summary), a body of any length
  (long bodies truncate with "Show all") and attachment chips (files, tickets, PRs,
  images). "Shared context" is a note tagged `context`.
- **Folding:** every section folds, and a folded head keeps a one-line digest (the
  brief's first words, ticket counts by state, ↑↓ and working counts). ⌥-click folds or
  opens them all. Folding the chain head leaves one digest line and gives the notes the
  room. The panel folds to the 36 px strip, with a badge for unseen notes. Fold state is
  per chain and persists. The note field and actions stay pinned under the scroll.
- New session in chain = the existing new-session popover (`NewSessionPopover`, the
  project "+"), opened with its Chain row preset to this chain. Model, Where (main
  checkout / new worktree) and Chain already exist; the only addition is one line
  under the prompt: "Under <parent session> · starts with the brief · Preview". Role, "hangs under" and "starts in" are removed: it
  hangs under the session it was started from. It starts with the brief inline plus a
  one-line pointer to the context notes, which the agent reads with `chain_notes` only
  if it needs them.
- Tickets carry status only; "needs you" belongs to sessions and shows as a pill on a
  session row (second round of comments).
- No manual chain creation (agents create chains). A session in no chain shows one
  quiet line with "Add to chain…".

## The idea

Today a chain is something you look at (sidebar nesting, the Chains tab, the graph).
This design makes it something you work in: it has a pin, a brief every member starts
from, shared context, and the actions you take on it. It needs no new surface: it is
what the right panel's Follow mode (right-panel state E) shows when the focused session
is in a chain.

## Decisions

1. **Panel (A).** Follow on and the focused session in a chain: the Chain tab shows, top
   to bottom,
   - the head: name, epic chip, pin, and a ⋯ menu;
   - progress;
   - the **brief**, with Edit;
   - the **shared context** (files, tickets, PRs, URLs, images), with + Add;
   - **this session in the chain**: who dispatched it, who handed off to it, its siblings,
     and the tickets it works and unblocks, with Graph opening `ChainOverviewView`;
   - the **notes** log;
   - a note field with a kind switch (note · ask · summary);
   - two actions: **New session in chain** and **Hand off**.
2. **Pinned chains (A, sidebar).** A pinned chain moves, with its members, into a
   Pinned section at the top of the sidebar, across projects, in drag order. It is not
   repeated under its project, because the chains redesign removed duplication on purpose.
   The project name shows in grey on the chain row.
3. **New session in chain (B).** Role, agent, parent and start point are chips. The
   parent is either the focused session (a handoff) or the orchestrator (a sibling).
   The start point is a new worktree, the parent's branch, or the project root. "Starts
   with" checkboxes choose what goes into the first prompt: the brief, the context, the
   last N notes, the parent's handoff summary, and a ticket.
4. **How agents get the brief (B2).** It goes as a fenced `<chain>` block in the first
   prompt, so it works for every CLI with no MCP. Agents with the oracle MCP can re-read
   it through a new `chain_brief` tool beside `chain_note`/`chain_notes`. Nothing is
   injected into HOME or CLI config (core rule).
5. **Brief editor (C).** A short brief, capped at 1200 chars because it goes into every
   prompt, plus an ordered context list. Saving with "Tell running members" checked
   posts a `brief changed` chain note, so running agents see it through the notes they
   already read.
6. **No chain (D).** The panel never sits empty. It offers "Start a chain from this
   session", with the name and brief drafted from the session's title and goal, or "add
   it to" a recent chain. The project + menu gains **New chain…**, which opens the brief
   editor and then B.

## Data this needs (none exists today)

- `chains`: `pinned_at INTEGER` (null = not pinned; orders the Pinned section),
  `brief TEXT`, and a name the user can edit (`create_named_chain` exists; a rename
  does not).
- `chain_context` (chain_slug, kind file|ticket|pr|url|image, ref, title, position).
- The parent link for "hangs under": a dispatch's parent session already gives the
  graph edge (`DispatchGraph`); a handoff gives the "handed off to you" edge.
- Oracle: `chain_brief` read tool; the dispatch path renders the `<chain>` block.

## Questions for the owner

1. Pinned chains move to the top (drawn) or stay in place and float first in their
   project?
2. Brief in the first prompt for every member (drawn), or only via `chain_brief`?
3. Should brief edits reach running members as a note (drawn), or also be typed into
   their pty?
4. New shortcuts ⌘⇧N (new session in chain), ⌘⇧K (new chain), ⌘E (edit brief): fine?
5. "Hand off" from the panel: is it the existing handoff flow, or a B sheet with
   "hangs under" fixed to this session?
