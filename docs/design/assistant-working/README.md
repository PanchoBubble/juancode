# Assistant pane: working state and context %

Ticket juancode-pki4. Designed in OpenPencil, document "assistant", new page
"pki4 · assistant working + context %". No approved frame was changed.

- `pki4-A-working-line.png`: frame "pki4 · A · Working line + Stop (recommended)" (`559876354:24548`)
- `pki4-B-context-motion.png`: frame "pki4 · B · Context %, Reduce Motion, motion spec" (`559876354:25509`)
- `pki4-C-alternatives.png`: frame "pki4 · C · Alternatives considered (not recommended)" (`559876354:25787`)
- `pki4-D-compact-in-place.png`: frame "pki4 · D · Compact in place near the limit (juancode-ffdj)" (`559876354:25862`)

The owner has not approved this design yet. Nothing gets built until they do.

## What the ask means

The owner asked: "can we also get a loading state designed for the assistant when
an agent is running and session %?" I read it as two things, both about the
Assistant chat pane (`AssistantChatView.swift`):

1. A working state while the assistant's own agent runs a turn. It should show
   that a reply is coming and roughly what the agent is doing.
2. The assistant session's context % in a calm place, plus what happens near the
   limit.

The code agrees with this reading. The pane already has one status line under the
last message. Today it shows a generic `ProgressView` with "Working…" when
`activity == .busy` or a message is pending. It shows no context % anywhere.
`AssistantModel`/`AssistantViews` (the brief and inbox) are not involved.

## Decisions

- **A: one working line under the conversation (recommended).** It replaces
  today's "Working…" line. It shows the sidebar's working mark (juancode-1nrs A:
  a 10 pt ring with an orbiting green arc, one shared clock), a phase label and
  the elapsed time. Phases:
  - Waiting for reply
  - Thinking
  - Running ‹tool›: the tool name only (owner decision). A chevron after it
    expands the command or input below the line, in mono, up to three lines.
  - Writing

  Because the mark is the sidebar's, the sidebar row and the pane read as one
  system.
- **Stop takes the send slot** while a turn runs and the draft is empty. Esc does
  the same thing. Stop sends Esc to the pty, which is the CLI's own interrupt. With
  text in the draft the slot stays Send (the CLI queues the message), and Esc
  still stops. After a stop the line reads "Stopped after Ns".
- **Waiting on dispatched sessions** is not a busy state: the assistant's turn is
  over. The line becomes a quiet list, "Waiting on N sessions", with each child's
  working mark and %. The composer stays usable. When you send the next message
  the list folds into a "N running" chip in the composer bar, left of the context
  %, with the working mark (owner decision). Clicking the chip unfolds the list
  above the composer; the chip leaves when the last child finishes.
- **Error or exit** is a red inline card with Resume. This is the existing
  paused/Resume path, with a reason added.
- **Context %** sits in the composer bar, left of Send. It is a 12 pt gauge with
  the % in caption grey, and uses the session badge's numbers. When no window is
  known it shows the tokens ("68k") with no gauge.
- **Near full: compact in place, no handoff** (owner addition, juancode-ffdj).
  Assistant chats get no purple handoff tint and no "New chat" banner. Frame D
  shows the flow:
  1. The chat crosses 80% while a turn runs. The % turns orange and reads
     "82% · compacts after this turn". Nothing interrupts the turn.
  2. When the turn ends, the sidecar sends `/compact`. The working line shows a
     new phase, "Compacting context", with the same mark. Stop is hidden (owner
     decision), because interrupting would leave the chat full. You can still send; the CLI queues
     the message. The composer bar reads "Compacting…".
  3. When it is done, a divider marks the spot: "Context compacted · was 82%".
     Earlier messages stay visible to you. The % reads "compacted" until the next
     turn reports a real number, then it is back to grey (for example 19%).
  4. If the compact fails, or the provider has no compact, the % turns red at
     95% and a notice banner says it will try again after the next turn. There
     is nothing to press.
  5. Clicking the % opens a popover with tokens, the window and the rule
     ("compacts itself at 80%, between turns"). There is no "Compact now"
     anywhere (owner decision): compaction is automatic only.
- **Reduce Motion, or an inactive window:** the sidebar's still mark (a solid
  ring with a centre dot). The label and the elapsed time still update.
- **Motion:** the same as 1nrs A (1.2 s per turn, linear, shared clock, 30 fps
  only while working). The label swaps without a transition. Phases shorter than
  400 ms are skipped so the line doesn't flicker.
- **Rejected:** C1, a ghost reply with skeleton bars. It promises text that may
  never come, and it has no room for the phase. C2, the composer edge. It reads
  as focus and pulls the eye away from the conversation.

## Data: what exists and what needs wiring

Already available in the pane:

- `model.activity(sessionId)`: busy / idle / waitingInput.
- The `/api/sessions/{id}/messages` feed (polled every 1 s while busy) carries
  `user`, `assistant`, `thinking`, `toolCall` (with `tool` and input text) and
  `toolResult`. The phase is the newest entry's kind. `AssistantChatView.rows()`
  currently drops `thinking`/`toolResult`; the phase reader needs them.
- `SessionMeta.usage` (`contextTokens`, `contextWindow`, `model`, `costUsd`) and
  `contextPressure(handoffTokens:)`, both used by the session badge today.

Needs wiring (small):

- **Compaction state** (for D): the app has to know that a compact is queued,
  running, done or failed. The sidecar knows when it queues and sends `/compact`;
  it could publish that as session state. Alternatively, the transcript readers
  could surface the CLI's compact markers. Today `juancoded-transcripts` emits
  nothing for them (Claude writes a `compact_boundary` system entry and a
  compact-summary user entry). Without this, the summary would also show up as a
  user bubble in the chat. `rows()` must turn it into the divider.

- **Turn start time:** a local timestamp taken when activity turns busy, for the
  elapsed counter.
- **Stop:** `session.write("\u{1b}")`, plus a "stopping" flag until activity is
  idle.
- **Child sessions of the assistant chat:** the "Waiting on" list needs sessions
  whose `parentSessionId` is this chat. Check that Oracle dispatches set
  `parentSessionId` to the assistant session. The sidecar passes one through in
  `session-notifications.ts`, but I did not confirm the dispatch path sets it.
- **Exit reason** for the error card: the exit code from `SessionMeta.exitCode`.

Not available: token-by-token streaming. Replies arrive a message at a time, so
"Writing" means the latest narration message is shown dimmed while the turn is
still running.

## Open questions

None left. The owner answered all four on 2026-12-08: Stop stays hidden during
compaction, there is no "Compact now", the tool line shows the tool name with a
chevron to expand the command, and the "Waiting on" list folds to a chip.

The OpenPencil document could not be saved into the repo: `save_document`
refused the worktree path as forbidden. It lives only in the open app tab, like
the earlier pages. The PNG exports into the repo worked.
