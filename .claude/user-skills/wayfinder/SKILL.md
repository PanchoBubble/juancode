---
name: wayfinder
description: Plan work too big for one session as a beads map of decision tickets, resolved one per session until nothing is left to decide. Use when the user says "wf", "/wf", "plan big" or "wayfinder", with a loose idea (chart a map) or a map id (work the next ticket).
---

Adapted from mattpocock/skills `wayfinder`. **Plan, don't do**: tickets are decisions, not
build slices. When the urge is to just build it, the map is done: hand off (an epic for
`run-loop`). Refer to tickets by title with the id beside it, never bare ids.

## In beads

- **Map**: epic labelled `wayfinder:map`. Description: `## Destination` (1–2 lines),
  `## Notes`, `## Not yet specified` (fog), `## Out of scope`. Decisions so far go in its
  notes: `bd update <map> --append-notes="- <title> (<id>): <gist>"`. To edit the
  description, re-read it (`bd show <map> --json`) and rewrite whole with `--body-file -`.
- **Ticket**: `bd create --parent <map> --no-inherit-labels -l wayfinder:<type> --type=decision`
  with body `## Question ...`. Types: `research` (AFK), `grilling` (HITL, default),
  `prototype` (HITL), `task` (work that unblocks a decision).
- **Blocking**: `bd dep add <blocked> <blocker>`. **Frontier**:
  `bd ready --parent <map> --unassigned`. **Claim**: `bd update <id> --claim`, before any work.
- **Resolve**: `bd comments add <id> "<answer>"`, `bd close <id> --reason="<gist>"`, append to
  the map's notes.

HITL tickets resolve only with the user answering; never answer for them. Grill one sharp
question at a time with a recommendation each. Research goes to juancode sessions
(`dispatch-agents`, `taskType:"research"`, or `"lookup"` for a quick fact) that post findings as a comment and close the ticket.

**Fog**: ticket a question once it can be stated precisely (even if blocked); otherwise leave
it in Not yet specified. Work past the destination is out of scope: close the ticket and add
one line to Out of scope.

## Chart (`wf <idea>`)

1. Grill to name the destination. 2. Grill breadth-first for open decisions; if there is no
   fog, say so and skip the map. 3. Create the map. 4. Create specifiable tickets, then wire deps
   in a second pass with real ids. 5. Dispatch research tickets in parallel. 6. Stop and report
   destination, frontier, blocked, fog. Resolve nothing by hand.

## Work (`wf <map-id> [ticket-id]`)

One ticket per session (research excepted). Load `bd show <map>`, pick the named ticket or
the first frontier one, claim it, resolve it per its label, record it, then update the map:
new tickets, graduated fog, out-of-scope rulings, invalidated tickets. When the frontier and
fog are empty, say the way is clear and offer the handoff. Other sessions may edit the map
concurrently.
