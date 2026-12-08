# Today at hand (proposal, Fable)

Status: proposal, 2026-12-07. Nothing here is implemented.

## The problem, as the code shows it

Today is good and nobody opens it. Three reasons, all visible in the code and the
live screenshot:

1. **It costs a navigation and it covers your work.** `TodayView` is an overlay
   over the detail area (`showingToday`), so opening it hides the session you were
   in. The cue to open it is one toolbar icon (`TodayToolbarButton`) that turns
   orange.
2. **Most of the time the board is empty.** In the live screenshot the four columns
   hold nothing ("Nothing needs you right now") and the only content is 7 FYI lines.
   A four-column board for zero cards and a list is the wrong shape for the common
   case.
3. **FYI is not actionable.** `snapshot.fyi` is `[String]`: prose lines, capped at
   20, reset by the next brief (`assistant-service.ts:499-516`). A line has no id, no
   link and no read state, so you cannot open the mail, mark one seen, or turn one
   into a task. Calendar lines are written by the triage model in UTC
   ("15:00–15:30 UTC"), although the calendar source has the real start time.

So "more at hand" is three jobs: a cue that is always in view, a list that opens
without leaving the session, and FYI rows you can act on.

## Recommendation: one list, three doors

Build **one compact, keyboard-first list** (`TodayList`) and open it from three
places. The board stays as the full view; it stops being the only one.

| Door | What | Phase |
|---|---|---|
| **Now strip** | Two or three lines pinned at the top of the session sidebar. Always in view. Click or `⇧⌘A` opens the list as a popover beside it, not over the terminal. | 1 |
| **Menu-bar item + global hotkey** | The same list in a floating panel, from any app. The icon's title carries the count or the next meeting. | 2 |
| **Bell and banners (juancode-spvz .6, .7)** | The same rows inside the notification center; `Do it` / `Done` on banners. | 4 |

Keyboard triage (`j/k`, `e`, `↩`) is part of the list, so every door gets it.

### What I am rejecting, and why

| Option | Verdict | Reason |
|---|---|---|
| Menu-bar popover | **Yes, phase 2** | The only surface that works while you are in a browser or Slack. Not phase 1, because it needs a status item, a panel and a hotkey, and the strip gets the habit started without any of them. |
| Global hotkey panel | **Yes, phase 2, same window as the menu-bar popover** | One panel, two ways to summon it. Two windows would be two things to keep in sync. |
| Slim sidebar strip | **Yes, phase 1** | Cheapest cue. The session sidebar is where your eyes already are. |
| Panels-column widget | No | That column already holds Assistant, PRs and Chains, each closable and scrollable. A fourth panel is one more thing below the fold. The Assistant panel there is a chat list, not a place for the day. |
| FYI inline in the Assistant chat | No | The chat is the real `claude` CLI in a pty. Injecting rows into it breaks the project's one rule. |
| FYI at the top of the session list | Partly | As one line in the strip ("7 FYI · 3 new"), not as a list. Seven mail lines above your sessions would push the sessions down, and sessions are why the sidebar exists. |
| WidgetKit widget | No | The app is a SwiftPM executable wrapped by `dev-app.sh`. A widget needs an app-extension target, an app group and a signed bundle, runs in its own sandboxed process that would have to reach the sidecar, and refreshes on a system budget, so a countdown is stale. The most expensive option and the least interactive one. |
| Morning focus strip | Merged | It is the Now strip in an expanded state, triggered by presence (below), not a separate surface. |
| Keyboard-first triage | **Yes, phase 1** | Without it the list is just a smaller board. |

## What to borrow

From memory of these products; not re-checked for this doc.

| Product | Borrow | Leave |
|---|---|---|
| **Things** | Today is one ordered list, not a board. Quick Entry: a global hotkey that captures a to-do from anywhere without opening the app. | Manual ordering and areas; the plan's ranking already orders items. |
| **Superhuman** | One key per action, auto-advance to the next row after acting, undo for a few seconds, and a real empty state as the reward. | Split inboxes. |
| **Linear inbox** | Unread dot, read on open, `H` to snooze, and rows that remove themselves when the thing is resolved elsewhere. | The two-pane detail view; a row's detail here is one preview line. |
| **Raycast** | The panel: summon, type to filter, `↩` runs the primary action, `⌘K` lists the rest, the footer names the keys. It never brings the main window forward. | Extensions, anything configurable. |
| **Arc** | Little Arc: a small window for a small job so the big window is not disturbed. Today's tabs archive themselves; FYI should expire by itself too. | Spaces. |
| **Notion Calendar** | The menu-bar title is the next meeting and its countdown; `Join` is one click. | A calendar view. macOS Calendar exists. |
| **Slack Activity** | One feed, a badge on the sidebar icon, and looking at the feed is what clears the badge. Default filter: unread. | Reactions-style noise; triage already drops `ignore`. |
| **Fantastical** | The icon carries information before you click, and the popover is the whole product for most uses. | Detach and pin. Add it only if the popover is missed when it closes. |

## The list (`TodayList`)

One SwiftUI view, 420 pt wide, used by the strip popover, the menu-bar panel and
later the bell. It reads the same `AssistantModel` snapshot the board reads and
calls the same actions (`assistant.doIt`, `assistant.done`, `itemAction(.snooze)`,
`itemAction(.dismiss)`, `.reviewDispatch`). No new sidecar calls in phase 1.

```
+------------------------------------------------------------+
| Today   Mon 7 Dec                  plan 8:00    Board  ⌘↩  |
+------------------------------------------------------------+
| NEXT                                            (phase 3)  |
|   15:00  Service Plan (Domenico)       in 2 h 10 m   Join  |
| NEEDS YOU  1                                               |
| > ? Agent task: review the launch checklist      Review ↩  |
|     Prepare a local proposal to review the launch che...   |
| TO DO  2                                                   |
|   ✉ Confirm the Lantern venue with Dana by Friday          |
|   ◷ Review the Lantern draft               due Wed 17:00   |
| FYI  7 · 3 new                                             |
| • ▦ Lantern sync moved to Thursday 15:00                   |
| • ✉ Gemini notes: Italian project cost meeting             |
| • ✉ Gemini notes: Product Engineering Q&A                  |
|   ✉ Gemini notes: Juan / Chris Etisalat sync               |
|   3 more                                                   |
+------------------------------------------------------------+
| ↩ Do it   e Done   h Snooze 1 h   o Open   x Dismiss   ⌘K  |
+------------------------------------------------------------+
```

Rules:

- **Empty sections are not drawn.** On a day like the live screenshot the list is
  the header, `NEXT` and `FYI`. No "Nothing needs you" hero.
- **Agent working and Done are a footer count** ("2 agents working · 1 done"),
  not sections. They are status, not things to act on. `⌘↩` opens the board for them.
- **The selected row grows one preview line** (`TodayText.card(_:).preview`), the
  way Superhuman peeks. Nothing else expands.
- **FYI shows unread first, five rows, then "n more".** Opening the list for two
  seconds marks what was shown as seen. Phase 1 keeps the seen set in UserDefaults
  (at most 20 lines, keyed by the line text); phase 3 moves it to the sidecar.
- **Order** is the board's: `TodayColumn.columns(items:ranked:seenOpen:)`, reused
  as is.

### Keys

| Key | Action | Exists today |
|---|---|---|
| `j` / `k`, `↓` / `↑` | Move selection | new |
| `↩` | Primary: `Do it` (task), `Review…` (agent task), `Approve` (approval), `Open` (FYI with a link) | actions exist |
| `e` | Done. Selection moves to the next row | `assistant.done` |
| `h` | Snooze 1 hour | `.snooze` |
| `x` | Dismiss | `.dismiss` |
| `o` | Open in Gmail / Calendar / Slack | `item.link` |
| `t` | FYI row: make it a task | phase 3 |
| `u` | Undo the last `e` / `x` / `h` within 5 s | new, client side |
| `⌘K` | The row's other actions, replacing the `…` menu | new |
| `⌘↩` | Open the full board | `openToday()` |
| `esc` | Close | |

Undo is a delayed commit: the row leaves at once and the action is sent after
5 s unless `u` is pressed. It needs no sidecar change, and it is what makes `e`
safe to press quickly. `Do it` is not delayed; it only starts a chat turn.

Single-letter keys work only while the list has focus. The popover and the panel
are their own key windows, so the terminal's key monitor (`SwiftTermLive`) never
sees them. On the board, the same keys apply once a card is selected.

## Door 1: the Now strip

Pinned above the project list in the session sidebar, under "WIP reviews". It is a
button; the whole strip opens the list as a popover on its trailing edge.

Something needs you:

```
+----------------------------------+
| ☀ Today          1 needs you   > |   orange
|   Review the launch checklist    |   top row of the list
|   2 to do · 7 FYI · 3 new        |
+----------------------------------+
| > luma-core                      |
| > bp-mock                        |
```

Quiet (the live screenshot's state):

```
+----------------------------------+
| ☀ Today   all clear · 7 FYI • 3  |   one line, secondary colour
+----------------------------------+
```

Meeting soon (phase 3, when the start time is structured):

```
+----------------------------------+
| ☀ Service Plan (Domenico)  12 m  |
|   2 to do · 7 FYI                |
+----------------------------------+
```

- One line when quiet, three at most. It must never push sessions far down.
- `⇧⌘A` changes meaning: first press opens the list popover, `⌘↩` or a second
  press goes to the board. The toolbar sun button does the same.
- If the sidebar is hidden, the toolbar button is the anchor.
- **Morning state.** When presence goes from away to at desk for the first time
  after the brief was generated (`brief.generatedAt`; presence from spvz.1's
  `isAway`), the strip shows its three-line form with "Start ↩" until you open the
  list once. This is the focus strip. It is triggered by you sitting down, not by a
  clock. Phase 4.

## Door 2: menu-bar item and quick panel

One `NSStatusItem` and one floating, non-activating `NSPanel` holding `TodayList`.
Clicking the item drops the panel under it; the global hotkey shows the same
panel in the upper third of the active screen. Neither brings the main window
forward.

Icon states, most important first:

```
 ☀ 2                          orange: 2 need you (same count as the toolbar button,
                              plus the router's open blocking items after spvz.6)
 ☀ Service Plan · 12 m        an event starts within 30 min (phase 3)
 ☀•                           unread FYI
 ☀                            nothing new
```

The panel is the list with an input row on top:

```
+------------------------------------------------------------+
| ☀  Filter, or type a request for the Assistant…            |
+------------------------------------------------------------+
| NEEDS YOU  1                                               |
| > ? Agent task: review the launch checklist      Review ↩  |
| TO DO  2                                                   |
|   ✉ Confirm the Lantern venue with Dana by Friday          |
|   ...                                                      |
+------------------------------------------------------------+
| ↩ Do it   e Done   h Snooze   ⌘↩ Send to Assistant   ⌘K    |
+------------------------------------------------------------+
```

- Typing filters the rows. `⌘↩` sends the text to the Assistant chat instead
  (`AssistantAction.message`), which is Things' Quick Entry: "remind me to send
  Dana the contract Thursday" from any app.
- While the input is empty, the single-letter keys act on the selected row. Once
  there is text, they type.
- Default hotkey `⌥⇧Space`, registered with Carbon `RegisterEventHotKey` (no
  Accessibility permission) and listed in Settings → Shortcuts as a new
  `ShortcutAction`.
- Use `NSStatusItem` plus our own panel, not SwiftUI `MenuBarExtra`: the hotkey has
  to open the same window, and `MenuBarExtra` has no supported way to open it from
  code.
- The status item needs the bundled app (`dev-app.sh` or the packaged `.app`), like
  banners do.

## Fit with presence-aware notifications (juancode-spvz)

The two must not become two inboxes. One rule separates them:

| | Bell / router (spvz) | Today |
|---|---|---|
| Holds | Interrupts raised by sessions and agents: needs input, `chain_ask`, approvals | Your day from mail, Slack and calendar: tasks, FYI, the plan |
| Urgency | Has an escalation timer to Telegram | Never escalates by itself |
| Record | Router's open-item list | Assistant snapshot |

Where they meet:

1. **Today's "Needs you" stops being a second copy.** Today it is built in the app
   from `assistantQuestions`, `assistantWaitingSessions` and `approvals`. Once
   `GET /api/notifications` exists (.6), `TodayList` renders that section from the
   router's list with the same row view the bell uses, including "→ phone in
   3 min". Acting in either place resolves both, because the router is the record.
2. **The menu-bar item is juancode's status item, not Today's.** Its count is the
   router's open blocking items plus Today's own. It is the notification center's
   face outside the window, so .6 does not need a second one.
3. **Banner actions (.7) cover Today cards.** A `notify_owner` card is already a
   Blocking router item; its banner gets `[Do it] [Done] [Snooze 1 h]` next to the
   session banner's `[Reply] [Open]`. Add this to .7's scope.
4. **Triage FYI does not go through the router.** FYI never notifies; it waits to
   be looked at. In the list, the router's Info class (finished turn, usage) and
   triage FYI share the `FYI` header as two groups, "Sessions" and "Sources".
5. **Presence drives the morning state** (above) and nothing else here. No new
   presence logic.
6. **Away digest (.8)** can end with one line, "Today: 2 to do, 7 FYI", so the phone
   tells you there is a plan without listing it.

## Data gaps to close (phase 3)

| Gap | Change |
|---|---|
| FYI is a string | `fyi: [{ id, sourceKind, occurredAt, text, link?, threadId }]`. The record's link is known at `assistant-service.ts:503`; keep it. Keep the old string array for one release for the iOS client. |
| FYI has no read state | One `fyiSeenAt` per assistant in service state, set by a `seenFyi` mutation. The phone and the Mac then agree. |
| FYI cannot become a task | A `promote` mutation that files the thread as a `proposed` item, the same path a `needs-owner` verdict takes. |
| No structured next event | `nextEvent: { title, startsAt, endsAt, joinLink? }` in the snapshot, read from the calendar source (`assistant-calendar-source.ts` has `start`). No model call. |
| Calendar FYI prints UTC | Falls out of the row above: the client formats `startsAt` in local time. Until then, give the triage prompt the owner's timezone. |

## Phases

Costs are my estimates in working days for one agent session plus review. I did not
prototype any of it.

| Phase | What ships | Touches | Cost |
|---|---|---|---|
| **1. Strip + list + keys** | `TodayList`; the Now strip in the sidebar; popover from the strip, the toolbar button and `⇧⌘A`; `j/k/↩/e/h/x/o/u/⌘↩`; FYI unread kept client side. Board unchanged. | Swift only: one new file, small edits in `RootView`, `TodayView`, `App.swift`. Roughly 350 lines. | 1.5–2 |
| **2. Menu bar + hotkey** | Status item with count, floating panel, global hotkey in Shortcuts settings, input row with filter and send-to-Assistant. | Swift only: status item, panel, Carbon hotkey. Roughly 250 lines. | 1.5 |
| **3. FYI you can act on** | Structured FYI with link, `seenFyi`, `promote`, `nextEvent`; `NEXT` section, countdown in the strip and the menu-bar title, local times. | Sidecar (`assistant-service.ts`, types, tests), Swift and iOS models. | 2 |
| **4. Join spvz** | "Needs you" from the router list, shared row view with the bell, banner actions for Today cards, morning state from presence. | After spvz.6 and .7 land; adds to them rather than a separate build. | 1 on top of those tickets |

Phase 1 is the habit: the cue is always in view, the list opens over nothing, and
one key clears a row. If the strip is not being used after a week, phases 2–4 will
not fix it and should not be built.

Not building: WidgetKit, a Panels-column widget, a pinned or detachable popover,
custom snooze times (only "1 hour" exists today), per-source FYI filters, and any
reordering by hand.
