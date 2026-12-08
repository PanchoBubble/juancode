# PR row actions + sidebar "N more" row

Ticket juancode-q876. Designed in OpenPencil, document "assistant", page
"q876 · PR actions + N more", three frames:

- `q876-1-sidebar-more-row.png`: frame "q876 · 1 · Sidebar "N more" row" (states A–D)
- `q876-2-pr-row-actions.png`: frame "q876 · 2 · PR row actions (PRs tab, 340 pt)" (A–E)
- `q876-3-new-session-popover.png`: frame "q876 · 3 · New session on a PR (popover)" (A–D)

Not approved yet. The owner reviews it before anything is built.

## Decisions

1. **"N more" is a disclosure row on the row grid.** A chevron sits in the 16 pt
   provider-icon column, the label at the title inset: "36 more · idle and done". "Show"
   is dropped, because the chevron already says the row opens. Resting stays quiet. Hover
   adds the project-header fill (#1C1C1E), a #2C2C2E chevron tile, a brighter label, a
   Space hint and a pointer cursor.
2. **Hint mode gives it a letter** from the same pool as the rows around it. The letter
   toggles the fold open and closed. Rows inside get letters only once opened.
3. **The toggle doesn't move when opened.** It turns into "Show less · 36 idle and done"
   with a ⌄ chevron, so its letter and click target stay where they were. IDLE / DONE
   groups and the capped, filterable box work as they do today.
4. **PR row hover = three actions: Review, Session, GitHub.** They replace the trailing
   facts while hovered.
   - Review opens the in-app diff review, the same path as a pasted URL.
   - Session opens the popover in frame 3.
   - GitHub opens the PR in the browser.

   Review and Session are labelled buttons of equal weight, and neither is blue,
   because a list row should not shout. GitHub comes last, after a hairline, as an
   outlined icon-only button:
   - it leaves the app, so it sits apart from the two in-app actions;
   - the GitHub mark needs no label;
   - icon-only keeps about 120 pt for the title at 340 pt panel width.
5. **What leaves the row**, and why: the row had too many small glyphs, each with an
   unclear meaning.
   - The reveal-in-sidebar / open-chat pill on the title goes.
     - Reveal: the watching agent's provider icon at the row's end already stands for
       that session, so clicking that icon reveals it.
     - Open dispatching chat: moves to the context menu.
   - The track eye (eye.circle) moves to the context menu as "Track PR" / "Stop
     tracking". A tracked PR shows the watching agent's provider icon.
   - The grey "review pending" eye is dropped, because pending is the default state.
     Approved (thumbs up) and changes requested stay.
6. **On a tracked PR, Session becomes "Ask agent"** with that agent's icon. The popover
   then sends to the watching session and has no agent picker (3·C). "New session on
   #…" in the context menu still starts a separate session. There the box is labelled
   "Message to <agent>" and is the message itself, after one line per toggle that is
   on; Send needs text or at least one toggle.
7. **No checkout open:** Session stays visible but disabled, and its tooltip says why
   (2·D). The popover shows the reason, "Open a checkout…", and a disabled Start (3·D).
   The Instructions box stays editable and keeps its text, so nothing is lost while
   the owner opens a checkout.
   Review and GitHub always work, because they need only the URL.
8. **The popover, not a sheet**, grows out of today's `PrSessionPopover`. It has:
   - a PR header (title, repo · branch → base, +/−);
   - a Claude / Codex / opencode segmented picker and a model menu, remembered per
     project (`NewSessionChoice`);
   - "Fix review comments", on by default when there are unresolved threads, with a
     count badge, and disabled with its reason when there are none;
   - "Request new review after pushing";
   - a line that always says what the session does by default (check out, summarize,
     wait);
   - an optional **Instructions** box (owner feedback), sent with the PR context and the
     toggles: the prompt is the PR context, one line per toggle that is on, then your
     text. It has focus when the popover opens;
   - Start session ⌘↩.
9. **⌘↩ sends, Return adds a line.** Instructions often run to several lines, and an
   accidental Return would start a session and make a worktree. ⌘↩ works from anywhere
   in the popover, and the button and the hint under the box both show it. Esc closes.
10. **Context menu:** the three row actions first, with the row keys, then the rest.
   - Review diff (R)
   - Session / Ask agent (S)
   - Open on GitHub (G)
   - New session
   - Reveal watching session
   - Open dispatching chat
   - Track / Stop tracking
   - Copy URL

## Open questions

1. Is it acceptable to hide CI, threads and review while hovering? The tooltip still has
   them. The other option keeps the CI glyph and squeezes the title further.
2. Should "Ask agent" on a tracked PR stay, or should Session always start a new
   session, with "ask the watching agent" moved to the popover as an option?
3. Should row keys R, S and G apply only to a keyboard-focused row, or should hint mode
   also give PR rows letters?
4. The subtitle for "Request new review" depends on the repo: a `/review` comment where
   one is configured, otherwise re-request earlier reviewers. Is showing the actual
   command enough?
5. The OpenPencil document "assistant" has never been saved to a file. The MCP server
   refused to save it from this worktree (forbidden path), so the frames live only in
   the open app tab until the owner saves it.
