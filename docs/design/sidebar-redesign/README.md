# Sidebar redesign: Needs you, Assistant group, session rows

Designed in OpenPencil (document "assistant", page 1, frame "4 · Needs you panel (sidebar)",
columns A–H; frames 1–3 to its upper left). Exports here:

- `sidebar-states-A-H.jpg`: the sidebar in eight states (A–H).
- `brief-chat-notifications.png`: 1 · Today as a brief, 2 · Brief chat (native chat, not a pty), 3 · Notifications.

Approved by the owner on 2026-12-08. The old Assistant dock on the right side
(`OracleDock.swift` and the views it hosts) goes away: the Assistant moves into the
sidebar as its own group (column H). The right side gets a new design for chains, PRs
and tickets (separate epic).

## Sidebar, top to bottom

1. **Needs you panel** (A–D). Orange count chip. Expanded: the items waiting on the owner,
   in priority order, the top one with why/deadline and actions (Review, Done, Snooze);
   footer "Next: <meeting> · N FYI · Brief ›". All clear (B): one line, never pushes the
   list down. Collapsed (C): one line, chip still counts, the top item's deadline inline.
2. **Assistant group** (H). A tinted purple card (bg #18151F, stroke #2E2640), gradient
   sparkle mark, always-visible "+ Chat". Each row is a separate assistant chat (one per
   topic), chat-bubble icon, title, then either an orange count (items it holds for you),
   an unread dot, or the last-message time. The Brief is pinned (sun icon) and starts fresh
   each morning. A chat that dispatched work shows its chain tag with the number running
   (`brief · 3`). "N older chats · Show". Clicking a chat opens it in the main pane as a
   native chat view (frame 2), not a terminal.
3. **Projects** (header "PROJECTS").
   - Project header: chevron, name, **the branch the main checkout is on** (branch icon;
     dim grey for the default branch, brighter for any other), active count (waiting +
     working; 0 shows nothing), "+" on hover (E: new-session popover).
   - Session row, one line, fixed 26 px, title truncates with "…" (never wraps):
     provider icon (Claude orange asterisk, Codex white ring, opencode "oc") · title ·
     **worktree folder icon** (only when the session runs in a worktree; none = main
     checkout, i.e. the branch in the header) · ±N uncommitted (yellow #FFD60A) · ↑N
     unpushed (grey) · chain tag on the chain's top session in that project only (colour +
     short name) · status dot (blue waiting, green working, grey idle) · context % (grey
     <60, orange 60–85, red >85).
   - **Chain nesting** (G option 3, chosen): dispatched sessions indent under their
     dispatcher with tree guide lines in the chain colour, 14 px per level. Show two
     levels; below that, descendants fold into a "› N" count on their parent; clicking
     opens that subtree in place; a waiting or failing descendant forces it open.
   - Idle and done collapse into "N more · idle and done · Show" (A); after Show (D) they
     group as IDLE / DONE with "Archive all" and "Show less".
   - Many sessions (F): expanded part capped at ~8 rows and scrolls, filter field,
     "Close N done". Row hover: × close and a ⋯ menu (Rename, Add to chain, Fork with
     other provider, Pin, Close (keep history) ⌘W, Delete session + worktree ⌘⌫, blocked
     if uncommitted or unpushed work).
   - New session (E): popover with provider tiles (keys 1/2/3), Model / Where / Chain,
     optional prompt, Start.

## How the owner works with the assistant (shown in H)

1. Talk in a chat, one per topic; it opens in the main pane as a chat.
2. It dispatches work: sessions land under their project tagged with the chat's chain colour;
   the chat row shows how many are running.
3. It comes back: a dispatched session that needs the owner shows in Needs you and as a
   message in its chat. Clicking a chain tag on any session jumps to the chat that started it.

## Open points

- 300 px sidebar is tight (titles cut ~16–20 chars); 320 px was suggested.
- The model list in the new-session popover (E) only shows Claude versions.
- With the assistant chat as the chain's top, the first session of a chain inside a
  project is just the chain's first session there, not its root.
