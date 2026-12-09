# PR row: age since opened, PR number set apart

Ticket juancode-pr-row-meta. Designed in OpenPencil, document "assistant", page
"pr-row-meta · age + PR number", one frame with five columns, all at the PRs panel's
340 pt width with the hover actions (Review, Session) shown on the third row and long
titles truncating:

- `pr-row-meta-1-current.png`: the row as built (`PrLine` in `PrsPanel.swift`), in
  Needs you and in Recently updated.
- `pr-row-meta-2-number.png`: four ways to set the number apart (A muted digits, B
  chip, C state colour, D monospace).
- `pr-row-meta-3-age-recommended.png`: the recommended age, in Needs you and in
  Recently updated.
- `pr-row-meta-4-age-alt-b.png`: alternative B, the age beside the number.
- `pr-row-meta-5-age-alt-c.png`: alternative C, the opened date.
- `pr-row-meta-overview.png`: all five side by side.

Not approved yet. The owner reviews it before anything is built.

## Decisions

1. **The number is a chip (2·B), the owner's pick on 2026-12-09** (the muted prefix 2·A was the first recommendation). `#28194` in secondary grey,
   with tabular digits (`.monospacedDigit()`), then the title in primary. It is a
   separate `Text`, so the number never truncates; only the title does.
   - A chip (2·B) puts a second chip on the row next to the stack position (2/3), and
     the two read as the same kind of thing. It also costs ~8 pt of title.
   - The state colour (2·C) replaces the state glyph and is the clearest, but a column
     of green numbers is loud, and draft vs open is then only a colour.
   - A monospace font (2·D) looks foreign beside SF Pro and is wider.
2. **The row has one age slot, at its end, and it means "opened" by default.** Every
   view shows it, Needs you (grouped) included: `prAgeLabel(pr.createdAt)`, the same
   label `GitHubQueueBadge` already shows at the end of its rows. It is tertiary grey,
   with no emphasis.
3. **Only Recently updated changes the slot (pr-sort open question 1).** There the
   slot shows the updated age instead, with a small pencil before it, so it never reads
   as the opened age. Under an hour stays a little brighter, as today. A row never
   shows two ages.
   - Recently opened: the opened age, which is also the sort key, so nothing changes.
   - Most unresolved threads: the opened age. Today it shows `updatedAt`; the sort key
     is the thread count, which the row already shows.
   - In code that is one change: `PrSort.stamp` returns `createdAt` for every sort but
     `recentlyUpdated`, `needsYou` included, and the row draws the pencil when the sort
     is `recentlyUpdated`.
4. **The tooltip carries both:** "Opened 3d ago · updated 4m ago", after the repo and
   title lines it has today.
5. **Old PRs stand out (owner, 2026-12-09):** an opened age of two weeks or more
   (`14d`, `3w`, `1y`) turns orange. It applies wherever the slot means "opened", so
   never to the pencil-marked updated age.
6. **The Recently updated sort bar says what its times mean (owner):** a quiet
   "✎ times: last updated" at the bar's right end, besides the pencil on each row.
7. **The decision card gets the same muted number (owner):** its title line reads
   `#25701` in secondary grey, then the semibold title, then the facts and the opened
   age (3·c).
8. **Hover is unchanged:** the facts and the age give way to Review and Session (or
   Ask agent). At 340 pt the title keeps ~105 pt while hovered with the muted prefix.

## Alternatives drawn

- **B, age beside the number (4):** the prefix reads `#28194 · 3d` on every row, and
  the end keeps today's sort stamp. Two ages on one row in Recently updated, told apart
  only by place, which is what the ticket asks to avoid. It also costs ~25 pt of title.
- **C, opened as a date (5):** the end shows `Dec 6`; Recently updated adds `4m` after
  it. The two never read the same, but it is the widest option, and a date takes more
  thought than "3d" to answer "is this rotting?".

## What it needs

Nothing new from GitHub: `createdAt` and `updatedAt` are already on `PullRequest`
(juancode-bgji).

## Open questions

Questions 1–3 of the first draft (orange for old PRs, a legend in the sort bar, the
decision card's number) were answered yes by the owner on 2026-12-09 and are decisions
5–7 above.

1. The OpenPencil document "assistant" is still unsaved; the frame lives in the open tab.
