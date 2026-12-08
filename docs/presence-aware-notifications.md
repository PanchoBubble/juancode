# Presence-aware notification routing (proposal)

Status: proposal, 2026-12-07. Nothing here is implemented.

## Problem

Telegram gets every notification, whether or not the owner is at the Mac. The Mac
already shows most of them, so at the desk each event arrives twice, and the phone
copy is the noisy one.

Wanted: at the desk, notifications land in juancode (app and macOS banners).
Telegram is for when the owner is away: screen locked, idle, asleep or lid closed.

## 1. How it works today

All Telegram output is produced in the oracle sidecar. None of it checks presence.

| Producer | Where | Trigger | Mac equivalent today |
|---|---|---|---|
| Session needs input / finished turn | `telegram.ts:1301` `notifySessionEvent` | activity stream, observed sessions and dispatch origin chat | Yes: banner via `AppModel.swift:2039` → `AgentNotifier.post` |
| Stuck advisory | `telegram.ts:1397` `notifyStuckEvent` | daemon stuck detector, 15 min cooldown | No |
| Usage / context threshold | `telegram.ts:1465` `notifyUsageSample` | usage latch | No |
| Assistant approval prompt | `telegram.ts:1152` `notifyGateEvent` | trust gate `pending` | Yes: `AssistantModel.swift:203` `toastApprovals` |
| Dispatch failed / queued dispatch started | `telegram.ts:1752` `startDispatchResultRelay` | `dispatch-results.jsonl` | No |
| `notify_owner` (assistant) | `assistant-notify-tool.ts:38` → `sendOwnerText` (`telegram.ts:1776`) | agent tool call; one ping per matter, 6 h cooldown, quiet hours | Yes: Today card and banner (`assistant-notifications.ts:99`, `AgentNotifier.postAssistant`) |
| `chain_ask` question | `chain-ask.ts:43` → `notifyOracleText` (`telegram.ts:1810`) | agent tool call | Handoff in the chain inbox, no banner |
| Result for a dead subscriber | `session-notifications.ts:599` → `notifyOracleText` | only when the child is `waiting_input` | Handoff if in a chain |
| `oracle_notify_session`, `POST /api/notify` | `index.ts:638`, `index.ts:1365` → `notifyOracleText` | Oracle decides | No |

Other facts that shape the design:

- A presence signal already exists. `PresenceReporter.swift` posts
  `away = locked || displayAsleep` to `POST /api/phone-alerts/presence`
  (`index.ts:1203`). Only the ntfy phone push (`phone-alerts.ts`) reads it.
- That signal is in memory and defaults to "not away", so a sidecar restart
  reports "at desk" until the app next changes state. It has no idle-time input.
- On this Mac, `ioreg -n Root -d1` exposes `IOConsoleLocked`, and
  `ioreg -c IOHIDSystem -d4` exposes `HIDIdleTime`. Both can be read on demand
  from the sidecar, with no app involvement and no polling.
- Quiet hours exist, but only for `notify_owner` (`ownerQuietNow`,
  `assistant-notifications.ts:30`). `urgency: high` bypasses them.
- Approval prompts are already edited in place when resolved (`telegram.ts:1180`).
  Nothing else on Telegram is cleared when handled on the Mac.
- The Mac banner for a session is cleared only when the session is selected
  (`AppModel.swift:820` `clearUnread`), not when it is answered from the phone.
- A notification-center panel (inbox, unread badge, inline reply and snooze) is
  built on branch `juancode/a528f42f` and not merged (juancode-zx0u).

## 2. What other products do

From memory of these products' documented behaviour; not re-checked for this doc.

| Pattern | Who | Detail |
|---|---|---|
| Phone only when desktop is inactive | Slack, Discord, Teams | Desktop activity suppresses mobile push. Slack and Teams offer "always" as an opt-out. |
| Grace delay before escalating | Slack ("as soon as I'm inactive" or after N minutes), Discord (push inactive timeout, 1 to 10 min) | Presence alone is too twitchy; a delay absorbs "I saw it, I'm coming". |
| Read on one device clears the others | Slack, GitHub, Apple (iPhone/Watch) | The read state is the shared record; clients withdraw their copy. |
| Forward only when the primary is locked | Apple Watch | The Watch alerts only while the iPhone is locked. Lock state is the main signal. |
| Inbox first, delayed digest for the rest | Linear, GitHub | Everything goes to the inbox; unread items are batched into a later email. |
| Priority that bypasses presence and quiet hours | Pushover (priority 1 and 2), ntfy (4 and 5), Apple time-sensitive, Slack "notify anyway" | A small urgent class always goes through. Pushover's emergency level repeats until acknowledged. |
| Quiet hours | all | Scheduled. Low priority is held, not dropped. |

What carries over: lock state is the strongest signal, idle time is the second, a
short grace delay matters more than precise presence, there are three priority
classes at most, and the inbox is the record that acks are synced against.

## 3. Proposed design

One router in the sidecar decides per notification. Producers stop calling
Telegram directly and hand the router an item.

### Presence

Computed in the sidecar, on demand, at the moment a notification is routed.

`away` is true when any of these holds:

- `IOConsoleLocked` is true (`ioreg -n Root -d1`).
- `HIDIdleTime` is 3 minutes or more (`ioreg -c IOHIDSystem -d4`).
- The app reported display asleep (the existing `PresenceReporter` POST).
- The app is not connected to the sidecar (`native-events.ts` connection state),
  because then nothing can show a banner.
- Any read fails. Unknown means away: a duplicate on Telegram is cheaper than a
  missed question.

The app's existing POST stays, and gains one use: it is the event that flushes
held items the moment the screen locks. Lid closed is covered by lock and display
sleep; clamshell mode with an external display counts as at desk, correctly.

### Priority classes

| Class | Items | At desk | Away |
|---|---|---|---|
| Urgent | `notify_owner` with `urgency: high`, dispatch failed | Mac and Telegram now | Telegram now, ignores quiet hours |
| Blocking | session needs input, `chain_ask`, approval prompt, undelivered prompt, `notify_owner` normal, `oracle_notify_session` | Mac only. Escalate to Telegram after 5 min if still open | Telegram now |
| Info | finished turn, stuck loop, usage threshold, queued dispatch started, `notify_owner` low | Mac only. Never escalates | One digest per chat per 10 min |

Quiet hours apply to Blocking and Info on Telegram for every producer, using the
one existing setting. Held items are sent when quiet hours end.

### States of one item

```
                 route(item)
                      |
            +---------+----------+
            | urgent             | not urgent
            v                    v
      SENT (Mac + TG)      away? ----yes----> blocking: SENT (TG)
                             |                info:     DIGEST (10 min window) -> SENT (TG)
                             no
                             v
                       HELD (Mac only)
                             |
       +---------------------+----------------------+
       | resolved            | info                 | blocking, and
       | on the Mac          |                      | 5 min passed or screen locked
       v                     v                      v
   DROPPED               DROPPED               SENT (TG)
   (never reaches TG)    (stays in inbox)           |
                                                    | resolved anywhere
                                                    v
                                         CLEARED (TG message edited to
                                         "handled", buttons removed;
                                         Mac banner withdrawn)
```

"Resolved" is read from state that already exists; no new ack protocol:

- Session item: the session leaves `waiting_input` (activity stream).
- `chain_ask`: the handoff is acknowledged or closed (`onChains`).
- Approval: the gate emits a non-pending state (already handled).
- `notify_owner`: the card is no longer `proposed`.

### UI

Recommendation: (d), a mix of two parts, and no HUD.

| Option | Cost | Fixes | Ack sync |
|---|---|---|---|
| (a) macOS banners with actions | Small. `AgentNotifier` exists; add reply and approve/deny actions | Noise, context switching for simple answers. Banners expire, so items can be missed | Withdraw the banner on resolve (`removeDeliveredNotifications`) |
| (b) Inbox in the app | Small now: the panel is built on `juancode/a528f42f` | Missed items. It is the record of what is open | The inbox reads the router's open items, so it is the source acks sync from |
| (c) Always-on-top HUD | Medium to large: new window, focus and multi-display rules, a second place for prompts | Blocking items seen sooner | Same as (a), plus its own dismiss state |
| (d) (a) + (b) | Sum of (a) and (b) | All three | Router state is the single record; banner, inbox and Telegram are views of it |

The HUD is skipped because a time-sensitive banner already stays on screen for a
blocking item, and the 5 minute escalation is the safety net. Revisit it only if
blocking items are still being missed after phase 3.

Banner for a blocking item:

```
+--------------------------------------------------+
| juancode                                    now  |
| fix-login-flow - luma-core                       |
| Waiting for your input                           |
|   [ Reply... ]   [ Open ]   [ Snooze 15 min ]    |
+--------------------------------------------------+
```

Inbox (toolbar bell, the juancode-zx0u panel, fed by the router):

```
 [bell 3]
+--------------------------------------------------------+
| Notifications                    Mark all read   Clear |
+--------------------------------------------------------+
| NEEDS YOU                                              |
|  ? fix-login-flow       Waiting for input        2m    |
|      -> phone in 3 min       [Reply] [Open] [Snooze]   |
|  ? chain bp-mock        "Use slot-03 or main?"   4m    |
|      [1 slot-03 (rec)] [2 main]         [Open]         |
|  ! Assistant approval   send email to ...        now   |
|      [Approve] [Deny] [Details]                        |
+--------------------------------------------------------+
| FYI                                                    |
|  v refactor-router      Finished, 3 files (+120/-44)   |
|  ~ nightly-tests        Context at 85%                 |
+--------------------------------------------------------+
| At desk. Phone gets blocking items after 5 min.        |
+--------------------------------------------------------+
```

The "-> phone in 3 min" line is the point of the panel: it shows what will
escalate, and acting on the row cancels it.

### Config

One file, `~/.juancode/notify-routing.json`, read by the sidecar, later edited
from the settings pane beside quiet hours (`AssistantViews.swift:276`).

```json
{ "mode": "auto", "idleMinutes": 3, "escalateMinutes": 5, "digestMinutes": 10 }
```

`mode` is `auto`, `always` (today's behaviour, the kill switch) or `never`
(Telegram only for Urgent). No per-producer settings until someone needs one.

## 4. Code changes

| File | Change |
|---|---|
| `apps/oracle-mcp/src/presence.ts` (new) | `isAway()`: the rules above. Takes over `away` from `PhoneAlerts`, so ntfy uses it too and loses its restart blind spot |
| `apps/oracle-mcp/src/notify-router.ts` (new) | `route(item)`: class, hold, escalation timer, digest window, resolve, flush on away. Holds the open-item list |
| `apps/oracle-mcp/src/telegram.ts` | The seven send sites in section 1 build an item and call `route` instead of sending. Command replies (`deps.send` inside handlers) are not touched |
| `apps/oracle-mcp/src/assistant-notify-tool.ts` | `OwnerNotifier.send` goes through the router; quiet-hours check moves into the router |
| `apps/oracle-mcp/src/index.ts` | `/api/phone-alerts/presence` also calls the router's flush; `GET /api/notifications` lists open items for the app |
| `apps/native/Sources/JuancodeApp/AppModel.swift` | Withdraw a session's banner when it leaves `waitingInput`; post banners for router items that have no Mac surface today |
| `apps/native/Sources/JuancodeApp/AgentNotifier.swift` | Reply, approve and deny actions (phase 4) |

Held items live in memory. After a sidecar restart the activity stream replays
`waiting_input`, so session items are re-held; a held `chain_ask` ping is lost
until the handoff list is reconciled. Persist the list if that bites.

## 5. Phases

1. **Gate.** `presence.ts`, `notify-router.ts`, and the session, stuck and usage
   producers. At desk: Info is dropped from Telegram, Blocking is held and
   escalates after 5 min or on lock. This phase alone removes most of the noise.
2. **Remaining producers.** Approvals, `notify_owner`, `chain_ask`,
   `oracle_notify_session` and the dispatch relay go through the router; quiet
   hours apply to all.
3. **Mac coverage and ack sync.** Banners for items that have none today;
   withdraw the banner when resolved elsewhere; edit the Telegram message when
   resolved on the Mac.
4. **UI.** Merge the notification center (juancode-zx0u), feed it from
   `GET /api/notifications`, show the escalation countdown, add banner actions.
5. **Away digest and config.** Info digest while away; settings pane for mode and
   the three durations.

Phases 1 and 2 are sidecar only. Phase 3 is the first that touches Swift.
