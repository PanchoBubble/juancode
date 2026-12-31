# @juancode/oracle-mcp

An MCP sidecar that exposes the juancode **Oracle** (the global orchestrator) to a
remote MCP client — e.g. the **Claude mobile app** — so you can manage global
issues, dispatch agents into projects, list running sessions, and talk to the
Oracle from your phone.

The pty/agent work always stays on the Mac (the CLAUDE.md prime directive). This
sidecar only **relays intent and reads state**:

| Tool                     | What it does                                        | Mechanism                                                                                                                                                                                      |
| ------------------------ | --------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `oracle_list_issues`     | List the Oracle's global `bd` items (ready-flagged) | `bd --sandbox list` in `~/.juancode/oracle`                                                                                                                                                    |
| `oracle_create_issue`    | Create a global tracker item                        | `bd create`                                                                                                                                                                                    |
| `oracle_dispatch`        | Spawn/seed an agent in a project                    | WS `create` with ack; falls back to `dispatch.jsonl` when the app is down                                                                                                                      |
| `oracle_dispatch_status` | What happened to a dispatch                         | merges `oracle-dispatches.json` + `dispatch-results.jsonl` + live `/api/sessions`                                                                                                              |
| `oracle_list_sessions`   | List live + persisted sessions                      | `GET` the native app's `/api/sessions`                                                                                                                                                         |
| `oracle_session_screen`  | What a session's pane shows right now               | `GET /api/sessions/:id/screen` — the RENDERED grid, not the byte log; falls back to `/scrollback` for a reaped pty or a core without the route                                                 |
| `oracle_ask`             | Ask the live Oracle agent                           | append `ask.jsonl` (native app tails it)                                                                                                                                                       |
| `oracle_session_handoff` | Hand a long session off to a fresh one              | `session-handoff.ts`: queue the note request, read the reply's note, WS `create` the successor, `createHandoff`, `sleepSession`. Also `POST /api/sessions/:id/handoff` (the native row action) |

`dispatch` is WS-first: with the app up you get a real ack (the session id, or the
real error for a bad path/provider); with the app down the dispatch is durably
queued in `dispatch.jsonl` and starts exactly once on the app's next launch (the
app persists its mailbox offset and dedupes by `dispatchId`). Outcomes are also
written to `dispatch-results.jsonl`, which the sidecar tails to relay failures
to Telegram. `ask` requires the **native app to be
running**. `list_issues`/`create_issue` work whenever `bd` is installed.

### Agent notifications

Dispatches with a resolved `fromSessionId` automatically register the parent before
creating the child. The response includes `subscriptionId`; the parent can end its
turn and receive status plus recent assistant output through the daemon's persisted
steering queue, without polling or keeping a background curl running. This uses the
same WebSocket activity events as the desktop dots and Telegram observers. Existing
Telegram chat routing continues to work for headless Oracle dispatches.

Right-click an agent in the native sidebar → **Session Alerts** to unsubscribe
receiving sessions, inspect the alerts it receives, or subscribe another running
session. Dispatch with `subscribe: false` (MCP or HTTP) to skip automatic alerts;
chain inheritance still works. Dispatch replies include the exact unsubscribe tool
and HTTP command. Stop an existing subscription with
`oracle_session_unsubscribe({id: "<subscriptionId>"})`; find ids using
`oracle_session_subscriptions({subscriber: "<parent-id>"})`. Subscribe again with
`oracle_session_subscribe` using the original dispatchId or child session id.

`oracle_session_subscribe` also follows an arbitrary session or queued dispatch:
`{subscriber: "<parent-id>", targetType: "session", targetId: "<child-id>"}`.
Use `targetType: "dispatch"` with a dispatchId before its session exists. Defaults are
`idle` (turn settled, not proof the ticket is complete), `waiting_input`, `exited`,
and `failed`; `busy` updates are opt-in through `states`. Full session ids or CLI
session ids identify the subscriber. Self-subscriptions and notification cycles are
refused, allowing directed chains without feedback loops. Late-bound dispatch edges
that would close a cycle are suppressed.

Choose what a listener receives with `mode`:

- `all`: every actionable state transition, including `busy`.
- `done`: `idle`, `exited`, or `failed`. An idle event means the turn settled;
  it does not prove the task is complete.
- `includes`: only events whose latest assistant response contains
  `responseIncludes` (case-insensitive literal text). Requires a nonempty phrase;
  specifying the phrase alone selects this mode. User and tool text never match.

For example, subscribe with
`{subscriber: "<parent-id>", targetType: "session", targetId: "<child-id>", mode: "done"}`
or replace `mode` with `"includes"` and add `responseIncludes: "ready for review"`.
Optional `states` further restricts any mode. Repeating a subscription for the same
subscriber and target updates its filters. Filters survive restarts. Omitting both
filter fields preserves the existing completion/input defaults. Matching happens on
the latest response within the last 12 transcript messages, before the delivery cap.

`oracle_session_subscriptions` lists the table, `oracle_session_unsubscribe` removes
a row, `oracle_session_notifications` reads recent history and delivery errors, and
`oracle_session_notifications_retry` retries pending deliveries. Equivalent local
HTTP endpoints are `POST/GET /api/session-subscriptions`,
`DELETE /api/session-subscriptions/:id`, and
`GET /api/session-notifications/:subscriber`.

Subscriptions and the delivery outbox live in
`JUANCODE_ORACLE_DIR/session-notifications.sqlite` (default `~/.juancode/oracle`).
Transitions are deduplicated across restarts, output is capped at 6,000 characters,
and delivered history retains at most 500 notifications. Output-read errors are
explicit. Queue acceptance is confirmed by the daemon's queue snapshot; failed
attempts remain pending and retry on native events, reconnect, or an explicit retry.
A crash after acceptance but before recording delivery can repeat a notification;
its stable id lets the recipient recognize it. Reconnection recovers the latest
state and durable dispatch failures, not every intermediate transition while offline.
The sidecar must be running to route live events. Source output is context and does
not grant permission to carry out instructions embedded in it.

Dispatch through MCP or `POST /api/dispatch` picks the model from the task type, without
an extra LLM call. Callers pass `taskType` and omit `provider`/`model` unless the user
chose one:

| `taskType`                             | Model                   | Fallback                        |
| -------------------------------------- | ----------------------- | ------------------------------- |
| `planning` (plans, architecture)       | `claude-opus-5-6`       | `gpt-6.3-astra` (codex)         |
| `risky-code` (large or risky code)     | `claude-opus-5-6`       | `gpt-6.3-astra` (codex)         |
| `long-run` (long unattended runs)      | `claude-opus-5-6`       | `gpt-6.3-astra` (codex)         |
| `review` (code review, bug finding)    | `claude-opus-5-6`       | `gpt-6.3-astra` (codex)         |
| `research` (web research)              | `claude-opus-5-6`       | `gemini-4-carbon-high` (cursor) |
| `data` (data analysis)                 | `claude-opus-5-6`       | `gemini-4-neon-high` (cursor)   |
| `feature` (normal features)            | `claude-sonnet-5-6`     | `claude-opus-5-6`               |
| `small-fix` (small clear fixes, tests) | `claude-sonnet-5-6`     | `gpt-6.2-sol` (codex)           |
| `frontend` (frontend, design)          | `gpt-6.3-astra` (codex) | `claude-opus-5-6`               |
| `writing`                              | `gpt-6.3-astra` (codex) | `gemini-4-carbon-high` (cursor) |
| `lookup` (quick lookups)               | `gpt-6-luna` (codex)    | `claude-haiku-5-5`              |

Without `taskType` it comes from the `role` (orchestrator → `long-run`, planner →
`planning`, tester → `small-fix`), else from a conservative reading of the prompt; a
prompt that says nothing, such as a bare ticket id, is a `feature`.

The fallback is used when the first choice's CLI is not installed, or when codex's own
model list (`models_cache.json`) lacks the model. Claude and Cursor publish no local
list, and usage limits or logins are not checked, so those still surface the CLI's error.

An explicit `model` wins; `model: "default"` preserves the CLI's configured model. A model
without a provider uses Claude. An explicit `provider` alone gets that provider's entry in
the row, else its strongest model (`claude-opus-5-6`, `gpt-6.3-astra`); other CLIs run
their own default. A pinned provider has no fallback. Override one cell with the sidecar
environment variable `JUANCODE_DISPATCH_<PROVIDER>_<TASK_TYPE>_MODEL` (for example
`JUANCODE_DISPATCH_CODEX_SMALL_FIX_MODEL`); `default` as the value keeps the CLI's
configuration. No CLI environment is replaced. Codex model IDs follow
[the official model guide](https://learn.chatgpt.com/docs/models).

The reply's `modelSelection` and dispatch registry expose provider, model, task type
and routing reason. Offline dispatches persist the chosen model so replay cannot
silently choose a different one. Direct writes to `dispatch.jsonl` bypass sidecar
routing; use the API/MCP entry point for automatic selection.

Every dispatch this sidecar creates is also recorded in `oracle-dispatches.json`
(args + outcome + the originating Telegram chat when there is one), the native app
persists the `dispatchId` on the session it spawns, and the `activity` broadcast
carries it back — so when a dispatched agent needs input or finishes, the bridge
pings the chat that dispatched it, no `/observe` needed. `GET /api/dispatches`
lists recent dispatches with their merged outcomes for the console.

## Two ways to reach it from a phone

1. **Web console (no Claude plan requirement).** The sidecar serves a mobile-first
   page at `/` plus a small REST API. Open `https://oracle.<your-domain>/?token=<token>`
   in a phone browser, authenticate once via Cloudflare Access (browser cookie), and use
   the **Issues / Sessions / Chat** tabs. **Chat** shows the
   Assistant's conversations, the same sessions as on the Mac. This is the path to use when custom MCP connectors aren't available on your Claude plan.
2. **MCP custom connector.** If your Claude plan supports custom connectors, add
   `https://oracle.<your-domain>/mcp?token=<token>` directly (see step 4 below). Same
   capabilities, exposed as MCP tools.

Both are gated by the same Cloudflare Access app **and** by the pairing token, the
contents of `~/.juancode/remote-token`: the sidecar does not verify Access's header, so
it does not trust it. The token stays in the URL, so treat that URL as a password.

### Headless chat auth (important)

The Chat tab shells out to `claude -p` in `~/.juancode/oracle`. The sidecar **strips
`ANTHROPIC_API_KEY` from that subprocess** so claude uses your **claude.ai
subscription + connectors** — identical to how the GUI Oracle authenticates (the key
is only present in interactive shells via `~/.zshrc`, never in the GUI app's login
env, and when set it _disables_ claude.ai connectors). Run `JUANCODE_CLAUDE_BIN` /
ensure `claude` is on PATH and logged in.

## Architecture

**This sidecar stays** — decided in juancode-52e8.14.7 and not to be re-opened. The
Swift core is retired in favour of `apps/juancoded` (Rust), and the daemon absorbs nothing of
what is here: Telegram, the phone console, voice transcription, triggers, cron, the
dispatch registry and the MCP server are not core work and gain nothing from Rust. The
seam is the one long-lived WS in `src/native-events.ts`, and it already survived the core
swap. The daemon owes this sidecar a complete `activity` stream, which it emits; the one
thing it now sends itself is the user's outbound notification webhook, because that has
to keep firing with the desktop app closed. See `apps/juancoded/README.md` →
"Notifications".

```
Phone (Claude app, custom connector)
  │  MCP over HTTPS  +  OAuth via Cloudflare Access
  ▼
Cloudflare Access  (Zero Trust — gated to your email)
  │  Cloudflare Tunnel (cloudflared on the Mac; no inbound ports opened)
  ▼
oracle-mcp  (this sidecar, 127.0.0.1:4281)
  ├─ bd / dispatch.jsonl / ask.jsonl   (Oracle control dir)
  └─ GET 127.0.0.1:4280/api/sessions   (native app's embedded server)
```

### What 4280 is

The sidecar always talks to `127.0.0.1:4280` (`JUANCODE_PORT` / `JUANCODE_API`).
What answers there is a **relay**: `/ws` is forwarded verbatim to the `juancoded`
daemon, and the REST session reads are answered from the desktop's mirror of the
daemon's rows. It is served by the SwiftUI app while that is up, and by
`juancode-serve` (`swift run juancode-serve`) while it is not.

There used to be a second answer here — the app's own in-process Swift core, which
served the full REST set out of its own registry. juancode-nqpm deleted it, so 4280
means one thing now.

| 4280 is               | `/ws`                   | REST                                            |
| --------------------- | ----------------------- | ----------------------------------------------- |
| a relay to the daemon | forwarded to the daemon | sessions + search + delete, everything else 501 |

The `juancoded` daemon on `JUANCODED_PORT` (4290) serves only `/health`,
`/api/health` and `/ws`, so pointing `JUANCODE_API` straight at it would leave the
session list, the delete and the PR webhook with nothing to answer them. The relay
exists so one address answers all of it. Its `/api/health` says what is behind it
(`{"core":"rust","relayingTo":"http://127.0.0.1:4290"}`).

Two consequences worth knowing:

- **Nothing serving 4280, daemon up.** The sidecar is blind even though the daemon
  is still running ptys: no notifications, no steering, no dispatch. That is what
  `juancode-serve` is for (juancode-eko6) — run it and the desktop can stay closed.
- **Capabilities are read, never assumed.** Anything the handshake does not
  advertise is refused with that list rather than reported as done. `/ws` frames the
  relay cannot answer come back 501 rather than silently succeeding.

## 1. Run the sidecar

```sh
pnpm --filter @juancode/oracle-mcp start
# → oracle-mcp listening on http://127.0.0.1:4281/mcp
```

Environment variables (all optional):

| Var                              | Default                 | Purpose                                                                                                                                                                        |
| -------------------------------- | ----------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| `ORACLE_MCP_PORT`                | `4281`                  | Port the sidecar listens on                                                                                                                                                    |
| `ORACLE_MCP_HOST`                | `127.0.0.1`             | Bind address (keep on localhost — the tunnel reaches it)                                                                                                                       |
| `JUANCODE_ORACLE_DIR`            | `~/.juancode/oracle`    | Oracle control dir (mailboxes + `bd` tracker)                                                                                                                                  |
| `JUANCODE_API`                   | `http://127.0.0.1:4280` | Native app's embedded server base URL                                                                                                                                          |
| `JUANCODE_BD_BIN`                | `bd`                    | Path to the `bd` binary                                                                                                                                                        |
| `TELEGRAM_BOT_TOKEN`             | _(unset)_               | BotFather token. When set, the sidecar long-polls Telegram and routes messages into the Assistant conversations the Mac and the browser console show. Unset ⇒ bridge disabled. |
| `ALLOWED_USER_IDS`               | _(empty)_               | Comma/space-separated numeric Telegram user ids allowed to use the bridge. Empty ⇒ every message is ignored.                                                                   |
| `JUANCODE_GH_WEBHOOK_SECRET`     | _(unset)_               | HMAC secret for `POST /api/github-webhook`. Unset ⇒ the endpoint answers 503 and PR tracking stays poll-only. See "GitHub webhooks" below.                                     |
| `JUANCODE_CONTEXT_ALERT_PERCENT` | _(unset)_               | Context-pressure line (percent of the model's window) that pings observing Telegram chats. Unset/`0` ⇒ no context pings. See "Cost + context alerts".                          |
| `JUANCODE_SESSION_SPEND_CAP_USD` | _(unset)_               | Estimated spend on one session that pings observing chats, in USD. Unset/`0` ⇒ no spend alerts.                                                                                |
| `JUANCODE_HANDOFF_ALERT_TOKENS`  | _(unset)_               | Context size in tokens past which observing chats are told a handoff would be cheaper (e.g. `250000`). Unset/`0` ⇒ no handoff pings. See "Session handoff".                    |
| `JUANCODE_CONTEXT_ROTATION`      | `compact`               | How a Claude or Codex session over the auto-rotation line gets its context back: `compact` in place, or `handoff` to a fresh session (the rollback). See "Session handoff".    |

### Cost + context alerts (juancode-lncw)

The native app derives per-session token/cost usage from the CLI's own transcripts
and puts it on `SessionMeta.usage` — including **context pressure**: what the live
conversation currently occupies of the model's context window (the newest turn's
input + cache tokens), against a window from the price table in the Swift core. The
sidecar reads that off the `sessionMeta` frames it already receives, so this adds
nothing to the wire protocol and nothing to any request path.

These pings are **off by default**: none of them needs a reply, and by default Telegram
only hears about sessions that do. Set the variables above to opt in.

`usage-alerts.ts` latches **one alert per crossing**, not one per poll: a session that
climbs past `JUANCODE_CONTEXT_ALERT_PERCENT` pings the chats observing it (plus the
chat a dispatch came from) once, then stays quiet while it keeps filling. A compaction
that drops it clear of the line re-arms the alert. A spend cap fires exactly once —
an estimate only grows.

Nothing here steers a session: no compaction, no pause, no cap enforcement. It exists
so a wall is visible before you hit it.

### Session handoff (juancode-u5q)

Cache reads dominate spend: a session at 400k context re-reads all of it every turn.
A second latch fires once when a session's context passes `JUANCODE_HANDOFF_ALERT_TOKENS`
(absolute tokens, off unless set; the Swift badge turns purple at 250k, set in
Settings › Sessions) and suggests a handoff.

A handoff (`oracle_session_handoff`, or the session row's "Hand Off to Fresh Session",
which calls `POST /api/sessions/:id/handoff`) runs `session-handoff.ts` once for both:
it queues a one-line request for a ≤60-line note between `<<<HANDOFF>>>` and
`<<<END HANDOFF>>>` (through the queue, so it never types over a draft), waits for the
session to settle, and takes the note from the reply. No note, a question back, or a
timeout refuses and changes nothing. Otherwise it spawns the successor in the same
checkout with the same provider, model and permission mode and the note as its first
prompt, records the handoff in the daemon's chain handoff history (making a chain for
the old session if it has none), and puts the old session to sleep — dormant and
resumable. Nothing is written to the repo or the worktree.

Automatic rotation runs while the sidecar is up for busy Claude and Codex sessions
at 80% of their reported context window. Both **compact in place**: once the
busy turn ends idle, `/compact` is queued into the same session, so its id, pane, queue,
subscriptions and chain role stay. On Claude the command asks the summary to keep decisions with
their reasons and to end by pointing at `oracle_session_search`, so what it dropped can be
looked up. Codex's `/compact` takes no instructions, so there only the description of
`oracle_session_search` says so. If the CLI compacts itself before the turn ends, nothing is
queued. `JUANCODE_CONTEXT_ROTATION=handoff` rolls both back to handing off.

Each rotation is a line in `~/.juancode/data/context-rotations.jsonl`;
`node scripts/context-rotation.mjs [--days 30]` compares Claude handoffs and compactions
over the 20 model calls after each switch.
Set `JUANCODE_AUTO_HANDOFF_PERCENT` to a
percentage below 100 to change the threshold, or `0` to disable it. Missing usage
or window information does not trigger rotation. Idle sessions and sessions waiting
for input are left alone. The successor keeps the provider and model and can itself
rotate on a later threshold crossing. The sidecar logs each attempt and its outcome.
Assistant chats (sessions in the Oracle control dir) always compact, on Claude, Codex and
opencode, whatever the flag. A compacted session can compact again after its context has
dropped back under the threshold.
There is at most one automatic handoff attempt per source session per sidecar lifetime;
a refusal is not retried automatically because its note request may still be queued.
This leaves room for a note but cannot guarantee beating CLI compaction during a
large turn. A fresh session reduces context size; actual token savings depend on
how much context the successor needs to reread.

### Telegram bridge (juancode-c6y)

With `TELEGRAM_BOT_TOKEN` set, a Telegram chat talks to one of the **Assistant's
conversations**: a real CLI session in the control dir, the same one the Mac and the phone
console show (`src/assistant-conversation.ts`). A message goes in through the daemon's queue;
the answer is that session's finished turn, sent whole to the chat that asked and to no
other. Transport is long-poll `getUpdates` (no webhook), so it works behind the existing
`oracle` Cloudflare Tunnel with no inbound port. Only users in `ALLOWED_USER_IDS` are
answered; everyone else is silently ignored.

`/new` (or `/start`) makes the next message start a conversation, `/chats` lists them and
`/chat <n|id>` continues one. Replying to an answer continues the conversation it came from.
Text starting with `/` that is not a bot command goes to the CLI as typed. The binding is in
`oracle-chat-bindings.json`.

Handing a message over runs off the poll loop, in order per chat, and nothing waits for the
turn. Each update is handled **at most once**: its id is saved in `oracle-telegram-inbox.json`
before anything acts on it. The answer owed is saved too (`oracle-telegram-awaits.json`), so
one whose turn ended while the sidecar was down is found in the transcript and sent then.

A sleeping conversation is woken first. A new one starts on Claude; when Claude cannot start,
on Codex, then OpenCode, and the chat is told which. A message is refused, with the reason, when
the conversation's CLI would not ask before sending (`src/assistant-gate-status.ts`).

**Conversations from before juancode-krvn.16** were headless Claude ones, listed in
`oracle-telegram-sessions.json` and `oracle-chat-sessions.json`. Each becomes a session the
first time it is used, with its history. Both files are only read and stay as a backup. One
whose transcript is gone from `~/.claude/projects` cannot be opened, and says so.

#### Replies and pings

Every session-scoped bot message (a needs-input or finish ping, a stuck advisory, a
`✅ Sent to` confirmation, an `/api/notify` ping) is logged with its Telegram message id
in `~/.juancode/oracle/oracle-telegram-outbound.json`. A Telegram **reply** to one of
them is resolved through that log and typed into that session's pty. A plain message
with no reply-to, or a reply to anything not in the log, goes to the chat's Assistant
conversation.

A message sent straight to the Bot API (curl with the token) is not in the log, so a
reply to it can only reach that conversation. To ping about a session so replies route back to
it, use `POST /api/notify` or the `oracle_notify_session` MCP tool:

```sh
curl -s -X POST 127.0.0.1:4281/api/notify -H 'Content-Type: application/json' \
  -d '{"sessionId":"<full session id>","text":"Need a decision on X"}'
```

To ask the human a decision from inside a chain, use the `chain_ask` MCP tool or
`POST /api/chain/ask` (`sessionId?`, `question`, `options` 2-4, `recommended`, `blocked`).
It records a pending handoff from the asking session to the human (the same chain
handoff record, visible in the chain graph) and pings Telegram once; a session outside a
chain is refused (409 on HTTP) with nothing written. The human answers from the
question inbox at the top of the native chain view or by replying to the Telegram ping;
either closes the handoff with the answer as its reason, and the daemon queues the answer
into the asker's session queue, once, for the close that wins.

A finish ping goes out once per result: a settle with no new reply (a replay, or a
busy→idle flicker) and a context-handoff turn send nothing.

#### Control keys (juancode-uigs)

A reply — typed or tapped — is **bracketed-pasted**, which is what makes it literal: the
CLI keeps the bytes and never reads them as keystrokes. So Esc, Ctrl-C and the arrows
needed a path of their own, and without it two things were unreachable from a phone:
interrupting a runaway agent, and answering a permission prompt, which is exactly what
claude stops on and drives with arrows + Enter.

A needs-input ping and a stuck advisory now carry a keypad (`Esc  ⌃C  ↑  ↓  ⏎`), and
`/keys <n|id>` posts one for any session. The phone console's live session view has the
same row, and `POST /api/keys {sessionId, keys}` / the `oracle_session_keys` MCP tool are
the programmatic forms.

The buttons send key **names**, never bytes: the vocabulary (`Enter`, `Escape`, `Tab`,
`Backspace`, `Space`, `Up`, `Down`, `Left`, `Right`, `C-a` … `C-z`) belongs to the core,
which resolves it on the `key` wire frame behind the `namedKeys` capability. A core too
old to know that frame gets the bytes resolved here instead — still raw, still never
bracketed-pasted. An unknown name is refused rather than typed into the agent's prompt
box.

Config is read from the process env, with a fallback `apps/oracle-mcp/.env`
(gitignored) loaded at startup — a real shell export always wins over the file. Copy
`.env.example` to `.env` and fill in `TELEGRAM_BOT_TOKEN` + `ALLOWED_USER_IDS` (the bot
is `@main_claw_mc_bot`, carried over from the deprecated juan-code Codex bot).

Smoke-test locally with the MCP Inspector or curl:

```sh
curl -s http://127.0.0.1:4281/healthz
curl -s -X POST http://127.0.0.1:4281/mcp \
  -H 'Content-Type: application/json' \
  -H 'Accept: application/json, text/event-stream' \
  -d '{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}'
```

## 2. Cloudflare Tunnel

Requires a domain on a Cloudflare-managed zone and `cloudflared` installed
(`brew install cloudflared`).

```sh
cloudflared tunnel login                     # authorize your zone
cloudflared tunnel create oracle             # creates a tunnel + credentials file
cloudflared tunnel route dns oracle oracle.<your-domain>
```

`~/.cloudflared/config.yml`:

```yaml
tunnel: oracle
credentials-file: /Users/<you>/.cloudflared/<TUNNEL-UUID>.json
ingress:
  - hostname: oracle.<your-domain>
    service: http://127.0.0.1:4281
  - service: http_status:404
```

Run it (and later install as a launchd service with `cloudflared service install`
so it survives reboots — pairs with the wake helper in juancode-u34.8):

```sh
cloudflared tunnel run oracle
```

## 3. Cloudflare Access (OAuth gate)

This is what lets the phone authenticate. In **Zero Trust → Access → Applications**:

1. **Add an application → Self-hosted.** Public hostname: `oracle.<your-domain>`.
2. **Advanced settings → enable "Managed OAuth".** This makes Access expose the
   standard OAuth 2.0 endpoints (`/authorize`, `/token`, dynamic client
   registration) that the Claude app's connector flow expects, and lets
   non-browser clients complete the flow.
3. **Policy:** Allow → Include → _Emails_ → your email. For the login method, a
   **One-time PIN** identity provider needs no external IdP.
4. Save. Access now intercepts unauthenticated requests to `oracle.<your-domain>`,
   runs the OAuth login, and injects a `Cf-Access-Jwt-Assertion` header before
   traffic reaches the sidecar. The sidecar ignores that header (anyone could forge
   it) and still asks for the pairing token.

> Note: Cloudflare's MCP-with-Access docs are written around Workers origins, but a
> self-hosted Access app is just _a public hostname_ and the Tunnel provides exactly
> that — so the same **Managed OAuth** toggle covers this tunnel origin. Validate the
> OAuth handshake end-to-end when you add the connector (step 4); that's the one part
> to confirm live.

## Session recall (`oracle_session_search` / `oracle_session_excerpt`)

Every agent already writes its sessions somewhere, so recall reads what is on disk
instead of capturing anything new — no vector DB, no extra runtime, no always-on worker.
`transcript-index.ts` keeps a SQLite FTS5 index at
`~/.juancode/data/transcript-index.db` and refreshes it on every search.

One store, several readers (an `IndexSource` each):

| agent      | source                                                     | incremental on                                 |
| ---------- | ---------------------------------------------------------- | ---------------------------------------------- |
| `claude`   | `~/.claude/projects/<slug>/<sessionId>.jsonl`              | file mtime + size, reading only appended bytes |
| `codex`    | `~/.codex/sessions/YYYY/MM/DD/rollout-*.jsonl`             | the same                                       |
| `opencode` | `~/.local/share/opencode/opencode.db` (`message` + `part`) | `time_updated`, message and parts alike        |

Every row carries its `agent`, and every hit returns it, so an answer can say which agent
said a thing. Rows are **never** merged across agents — two agents saying the same thing
is a signal. `agents: ["opencode"]` narrows a search; omit it for all of them.

The opencode DB is opened read-only and never written to (a live opencode session holds
it in WAL mode); if a read-only open is refused, the reader falls back to a throwaway
copy. opencode stores reasoning as plain text, so recall reaches the real thinking there,
unlike Claude Code's transcripts and Codex's, whose reasoning and compaction summaries are
encrypted.

Two tools, on purpose:

| tool                     | returns                                                                      |
| ------------------------ | ---------------------------------------------------------------------------- |
| `oracle_session_search`  | compact hit list — id, agent, session, project, branch, ts, one-line snippet |
| `oracle_session_excerpt` | full text for **one** id, optionally ±N surrounding turns                    |

Dumping matches straight into context is what makes transcript recall expensive, so the
hit list carries no bodies. Ask for the ids that look relevant, nothing more.

First call builds the whole index (~9s for 940 Claude files / 121k entries here, plus
~4s for 3.3k opencode messages); later calls refresh in ~100ms. Overrides:
`JUANCODE_CLAUDE_PROJECTS_DIR`, `JUANCODE_CODEX_SESSIONS_DIR` (default follows `CODEX_HOME`),
`JUANCODE_OPENCODE_DB`, `JUANCODE_TRANSCRIPT_INDEX_DB`.

The index is **local only**. Transcripts contain confidential tool output, so nothing
here fans out on its own — no web-console view, no Telegram surface. Callers decide what
to surface.

## Chains (`chain_*` tools, Telegram `/chains`)

A chain is a named, cross-project group — sessions (Oracles included), tracked PRs,
beads issues and Linear tickets — that the **daemon** keeps (see
[apps/juancoded/README.md](../juancoded/README.md#chains-named-groups-of-work)). The
sidecar holds no copy of its own: `native-events.ts` mirrors the book off the shared
`:4280` socket and every write goes to the core and waits for its `chainResult`.
`src/chains.ts` is the one reader and writer, so the tools and Telegram describe a chain
the same way.

| Tool           | What it does                                                                         |
| -------------- | ------------------------------------------------------------------------------------ |
| `chain_list`   | chains with a member count per kind; `state` = `active` (default), `inactive`, `all` |
| `chain_show`   | one chain, members grouped by kind; sessions carry project, provider and live status |
| `chain_create` | a new active chain; the slug is its id forever (`auth-rewrite`)                      |
| `chain_add`    | tag an item in, **moving** it out of any other chain (one chain per item)            |
| `chain_remove` | untag an item; with `slug`, only if it is still in that chain                        |
| `chain_close`  | mark it inactive; members stay tagged                                                |

Members are `kind` + `ref`: a session id (a unique prefix is resolved), a PR's tracked
key `<absolute repo path>#<number>` (or the number plus `prCwd`), a beads id, a Linear
identifier. `title`/`url` are a snapshot for the kinds the daemon cannot look up.

On Telegram, `/chains` lists the active chains numbered, `/chains all` every chain, and
`/chains <n|slug>` shows one. Read-only by design: tagging is the Oracle's job.

**Dispatches inherit the dispatching session's chain.** `oracle_dispatch` sends
`create.fromSessionId` (daemon capability `chainInherit`) so the new session joins the
dispatching session's chain — and the daemon starts a chain, named after that session,
when it is in none. The shared MCP endpoint does not know which session is calling, so
`src/dispatch-origin.ts` works it out: the `fromSessionId` the caller passed (a Claude
Code `$CLAUDE_CODE_SESSION_ID`, matched against `cliSessionId`, or a juancode id or
prefix), else the one running Oracle session in the control dir that is busy — an
Oracle making a tool call is mid-turn. Anything else (several busy, none, the headless
phone chat dispatching) sends no source; the daemon creates a chain named after the
dispatched session instead. Every dispatch gets a chain, including queued replay. The field goes
on the wire only once that socket's `serverInfo` advertises `chainInherit`, and rides the
`dispatch.jsonl` line for the queued path. `POST /api/dispatch` resolves a given
`fromSessionId` the same way and infers nothing; the dispatch-ticket skill passes its own
`$CLAUDE_CODE_SESSION_ID`.

## Notes (`note_*` tools)

The daemon's standalone notes (see [apps/juancoded/README.md](../juancoded/README.md#notes)),
not a chain's notes log (`chain_note` / `chain_notes`).

| Tool          | What it does                                                                         |
| ------------- | ------------------------------------------------------------------------------------ |
| `note_search` | compact hits (id, revision, metadata, excerpt) and the total; run it before creating |
| `note_get`    | one whole note by exact id                                                           |
| `note_create` | a new note; titles are not deduplicated                                              |
| `note_update` | edit by exact id at the revision read; omitted fields stay, null clears              |

A `note_update` at an old revision writes nothing and returns `currentNote` for the agent
to reconcile, so an agent never overwrites the user's edit.

## Agent-requested reviews (`oracle_review_*` tools; juancode-geyo)

An agent asks the owner to review something inline in the app's review panel.
`oracle_review_create` saves a snapshot, opens it and returns its id at once;
`oracle_review_open` shows it again and `oracle_review_read` returns the feedback given so
far. A snapshot never changes, so edited content needs a new review.

- **Sources**: `{"kind":"workingTree"}` (the asking session's checkout vs HEAD),
  `{"kind":"patch","patch":"…"}` (unified diff; `diff --git` headers when it has several
  files), or `{"kind":"files","files":[{"path":"plan.md","text":"…"}]}`, where a file may
  carry `before` and `after` instead of `text`. Only `workingTree` needs git. Limits: 100
  files, 400 KB per file, about 1 MB in all.
- **Storage**: the daemon keeps each one in its data directory
  (`~/.juancode/rust-core/reviews/<id>/review.json`), feedback
  included. Unsent comments are the app's own review drafts. Both survive a restart.
- **Feedback** goes through the asking session's message queue, so it waits for a busy agent
  and, if the session has stopped, goes in when it is reopened.
- **Routes** on 4280: `POST /api/reviews`, `GET /api/reviews/:id` (relayed to the daemon) and
  `POST /api/reviews/:id/open` (answered by the app; `opened:false` when nothing was shown).
  The app submits to the daemon's `POST /api/reviews/:id/submit` itself.

The `artifact-review` skill (`.claude/user-skills/artifact-review`) tells agents when to use
it; it is linked into `~/.claude/skills` and `~/.agents/skills`.

## Design docs (`design_*` tools, `/api/designs*`; juancode-st5u.2)

The sidecar hosts [`@open-pencil/core`](https://www.npmjs.com/package/@open-pencil/core)
headless (`src/design.ts`), so the native app can show a project's design frames and agents
can read and edit the same docs without the OpenPencil app running.

- **Where docs come from:** every `*.fig` file under `<project>/designs/` (recursive). No
  config. The native Designs panel passes the selected session's main checkout as `<project>`,
  so a design committed in a worktree shows there only once the main checkout has it. Agents
  close that gap by landing the design and fast-forwarding the main checkout (`--ff-only`), per
  the `juancode-designs` skill (`.claude/user-skills/juancode-designs/`), rather than writing
  into the main checkout, which would make the owner's next `git pull` fail (juancode-t69l). Only `.fig` files are listed, not `.pen`.
- **One design per file, its states together:** states of one screen (default/hover,
  before/after, now/proposed) go in one top-level Section or are named `Screen / State`; the
  Designs panel shows them as one screen with switchable states. It also groups
  `Screen · State`, `Screen - State`, `Screen – State` and `Before · Screen` (juancode-3jpq),
  but a Section or `/` is what to write.
- **One in-memory doc per file**, shared by the HTTP routes and every agent. Operations on a
  file run one at a time. A doc whose file changed on disk (saved from another editor) is
  reloaded before the next operation, never overwritten from the stale copy.
- **Saves:** a tool that mutates writes the whole file back right away with core's
  `writeFileAtomic` (temp file + rename), so a crash or failed export leaves the old file.
  A call whose arguments fail validation changes nothing.
- **Lazy:** core (~237MB with CanvasKit WASM) is imported on the first design request, not
  at startup. First open of a doc takes a few seconds (import, font scan, parse); a frame
  render ~0.5-2s, then cached until the next edit.
- **Fonts:** core's bundled faces (Inter, …), plus faces from `/System/Library/Fonts`,
  `/Library/Fonts` and `~/Library/Fonts`, loaded per family/style as a doc needs them.
  Core's default web font providers (Google Fonts etc.) stay on as the last fallback, so a
  missing family may be fetched by name.
- **Tools:** core's tool set minus anything with network access or code eval
  (`search_stock_photos`, `generate_image`, `generate_vector`, `search_web`,
  `search_icons`, `insert_icon`, `get_icons`, `eval`). They are not registered one by one
  (~110 schemas in every session's context); agents use five MCP tools:

| Tool              | Input                | Does                                                                                                                           |
| ----------------- | -------------------- | ------------------------------------------------------------------------------------------------------------------------------ |
| `design_docs`     | `{project}`          | `[{path, name}]` of the project's `.fig` files                                                                                 |
| `design_frames`   | `{path}`             | pages with their top-level frames `{id, name, width, height}`; a top-level Section lists its children with `group: {id, name}` |
| `design_comments` | `{path, frame}`      | a frame's comment threads with region and layer ids (`nodeIds`)                                                                |
| `design_tools`    | `{name?}`            | list of core tools (`name, mutates, description`), or one's schema                                                             |
| `design_call`     | `{path, tool, args}` | run a core tool on the doc; mutating tools save the file                                                                       |

`design_call` returns the tool's JSON, or an image block for `export_image`.

Architecture diagrams (`<project>/architecture/<topic>/*.c4`, LikeC4) are edited as files, so
there is one more tool: `architecture_check {path, fromSessionId}` returns errors and warnings
with file and line and the views changed since the last commit, and links the diagram to the
session. See the `juancode-architecture` skill (`.claude/user-skills/juancode-architecture/`).

When a `design_call` replies to (`reply_to_comment`) or resolves (`resolve_comment`) a thread
the owner started, the owner is pinged through `notify_owner` (Today card + Telegram), one
matter per doc (`design:<path>`) (juancode-qm7c). The Designs rail also dots a doc that changed
since the owner last opened it.

`assistant_sources_read {kinds, query?, from?, to?, sync?, limit?}` is the read-only route from
any agent session to the Assistant's calendar, Gmail, Slack, GitHub and beads records, under each
source's enable, account and window rules (`assistant-source-tools.ts`).

HTTP routes for the native Designs panel (behind the same auth as every route; errors are
`{error}` with 400 bad input, 404 unknown file/node, 500 otherwise):

| Route                                                               | Returns                                                                                                                                |
| ------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------- |
| `GET /api/designs?project=<abs path>`                               | `[{path, name, mtimeMs}]`; `mtimeMs` moves on every save, so the Designs panel polls this to know what to refetch                      |
| `GET /api/designs/frames?path=<abs .fig path>`                      | `[{id, name, frames: [{id, name, width, height}]}]`                                                                                    |
| `POST /api/designs/frames/delete` `{path, ids}`                     | delete frames (or a Section) from the doc; saved like an agent edit                                                                    |
| `GET /api/designs/frame.png?path=…&id=<node>&scale=1`               | `image/png` of that node; `scale` in (0, 4]                                                                                            |
| `GET /api/designs/comments?path=…&frame=<id>`                       | the frame's threads, resolved too: `[{id, text, author, resolved, region: {x, y, width, height}, nodeIds, replies}]` (juancode-st5u.4) |
| `POST /api/designs/comments` `{path, frame, region, text}`          | new comment on a frame region (frame points; 0 × 0 = pin)                                                                              |
| `POST /api/designs/comments/update` `{path, id, reply?, resolved?}` | reply to, resolve or reopen a thread                                                                                                   |

Core comments anchor to a point only, so a comment's region and the layers inside it are
kept beside the doc in `<doc>.fig.regions.json`, keyed by the core comment id; the core
comment is pinned on the frame at the region's top-left, so OpenPencil still shows it.

### Live canvas room (juancode-wq6i.11)

`ws://…/api/designs/room?path=<abs .fig path>` lets a canvas edit a doc together with the agents
(`src/design-room.ts`, on `@open-pencil/collab`). The sidecar stays the only writer of the file.
The room opens with the first canvas; with none, nothing here runs. The upgrade follows the same
origin and token rules as the routes.

- **Joining:** the sidecar first sends `{epoch, saved}`. The canvas answers `{"join": "<epoch>"}`,
  then syncs; binary frames are collab's messages (`src/design-room-frame.ts`, which has no Node
  imports, so the page can use it). An epoch the canvas has not seen (a restart, a reload from disk)
  is a new history: open a fresh room with `holdsDocument` before joining. An old epoch is refused,
  because merging it would double every layer.
- **Order:** what a canvas sends goes through the doc's queue, so it never lands in the middle of
  a tool call or a save.
- **Saves:** 250 ms after an edit, then a design event with `tool: "canvas"` and no `sessionId`.
  `{saved: false}` means edits are waiting, `saveError` why the last save failed (retried every
  5 s). A normal stop writes what is waiting; a crash loses at most what was not saved yet.
- **File changed on disk:** checked every 2 s while a canvas is open and before each save. The disk
  version wins and the socket closes with 4000 to rejoin; `{editsLost}` comes first if that dropped
  unsaved edits.
- **Memory:** a doc with a canvas open, or with unsaved edits, is never evicted.
- **The page:** `apps/design-canvas` (OpenPencil's editor, juancode-wq6i.12), shown by the native
  app's Designs viewer when View is set to Live canvas. `pnpm jc start|restart|watch` rebuilds it (`scripts/build-canvas.sh`)
  when its sources or the lockfile changed; a failed build leaves `dist-error.log` and no page.

- **Pins and regions** (juancode-wq6i.13): the app sends the page its marks
  (`window.designCanvas.marks`, the same pins and threads as the picture view) and the page draws
  them over the camera (`apps/design-canvas/src/marks.ts`). It posts back `{pin}` or `{open}`; the
  draft, chat and comment routes stay the app's. A draft pin may carry `nodeIds` (sent from a
  selection), which win over the layers under its region.

| Route                                    | Returns                                                                                    |
| ---------------------------------------- | ------------------------------------------------------------------------------------------ |
| `GET /api/designs/fonts`                 | the Mac's font families, for `fontManager.setHostFontCatalog`                              |
| `GET /api/designs/font?family=…&style=…` | one face's bytes, for `setHostFontLoader`                                                  |
| `GET /designs/canvas/`                   | the canvas page, from `apps/design-canvas/dist`, under a strict CSP; 404 until it is built |
| `GET /api/designs/canvas`                | `{available, reason?}`: whether that page is built, and the build's error if not           |

```sh
P=$(pwd); F=$(curl -s "localhost:4281/api/designs?project=$P" | jq -r '.[0].path')
ID=$(curl -sG localhost:4281/api/designs/frames --data-urlencode "path=$F" | jq -r '.[0].frames[0].id')
curl -sG localhost:4281/api/designs/frame.png --data-urlencode "path=$F" --data-urlencode "id=$ID" -o frame.png
```

## SessionEnd memory candidates

`memory-candidates.ts` runs as a `SessionEnd` hook (wired in `.claude/settings.json`).
When a session ends it digests its own transcript, asks a cheap model for at most three
facts that were **non-obvious**, and appends them to
`~/.claude/projects/<slug>/memory/CANDIDATES.md`.

It never writes `memory/*.md` or `MEMORY.md` — promoting a candidate stays a manual act,
which is what keeps the curated set worth reading. It also skips sessions under 12 turns,
drops candidates whose slug already exists (or was already proposed), drops near-dupes of
the existing index, rejects anything matching a credential/contact pattern, and always
exits 0 so it can never block a session ending.

It runs as plain `node …/memory-candidates.ts` — Node ≥ 22.18 strips the types — so the
hook needs nothing installed from this repo.

Env: `JUANCODE_MEMORY_CANDIDATES=0` to disable,
`JUANCODE_MEMORY_CANDIDATES_MIN_TURNS`, `JUANCODE_MEMORY_CANDIDATES_MODEL`,
`JUANCODE_MEMORY_CANDIDATES_DEBUG=1`. To run it in every project rather than just this
one, move the same hook block into `~/.claude/settings.json` with an absolute path.

## GitHub webhooks (tracked-PR fast path)

The native app's PR tracker normally polls `gh` every 60s. With webhooks wired up,
GitHub pushes events instead and the poll demotes to a **~5-minute slow reconciler**
that only catches missed deliveries. The chain:

```
GitHub  →  https://oracle.<your-domain>/api/github-webhook   (sidecar, HMAC verify)
        →  http://127.0.0.1:4280/api/pr-webhook              (native app, repo + PR number only)
        →  PrTrackingEngine.refreshPr                        (re-fetches via gh, classify/inject/notify)
```

The event is a **trigger, not a payload** — the native side re-fetches PR state via
`gh` itself, so nothing from the webhook body is trusted beyond repo + number.

### Setup

1. **Pick a secret** and export it as `JUANCODE_GH_WEBHOOK_SECRET` in **both** places:
   - the sidecar's env (`apps/oracle-mcp/.env` or a shell export) — it verifies each
     delivery's `X-Hub-Signature-256` against it; unset ⇒ the endpoint returns 503.
   - the **native app's** environment (the shell you launch `dev-app.sh` / `swift run`
     from) — seeing the var is what switches the tracker's poll from 60s to the 300s
     reconciler (`Config.prPollInterval`). If only the sidecar sees it, webhooks work
     but the app keeps fast-polling; if only the app sees it, you get slow polls and
     **no** fast path.

   ```sh
   # generate one
   openssl rand -hex 32
   ```

2. **Cloudflare Access bypass for the webhook path.** GitHub's webhook deliveries
   can't complete Access's OAuth login, so the Access gate must exempt exactly this
   path. Security for the path then rests **entirely on the HMAC secret** — that is
   why the sidecar rejects unsigned/badly-signed requests before reading anything.

   In **Zero Trust → Access → Applications**:

   1. **Add an application → Self-hosted**, hostname `oracle.<your-domain>`,
      path `api/github-webhook` (a path-scoped application; more specific paths
      win over the site-wide app from step 3 above).
   2. Give it a single policy with action **Bypass** → Include → _Everyone_.
   3. Save. Everything else on the hostname stays behind the existing Access app.

   (Equivalent via API: create an app with `domain: "oracle.<your-domain>/api/github-webhook"`
   and a `decision: "bypass"` policy. The tunnel ingress needs no change — the path
   still routes to the sidecar on `127.0.0.1:4281`.)

3. **Create the repo webhook** (after step 2 is live, or deliveries bounce off the
   Access login page):

   ```sh
   JUANCODE_GH_WEBHOOK_SECRET=... scripts/setup-github-webhook.sh owner/repo your-domain.com
   ```

   The script (repo root `scripts/`) resolves the repo via `gh`, skips creation if a
   hook already points at the URL, and subscribes to `pull_request`,
   `pull_request_review`, `issue_comment`, and `check_suite`. It never prints the
   secret.

### Verify rollout

- [ ] `curl -s -X POST https://oracle.<your-domain>/api/github-webhook -d '{}'` returns
      **401** (bad signature) — not an Access login page (bypass works), not 503
      (secret is set), not 404 (tunnel/route works).
- [ ] GitHub → repo → Settings → Webhooks → the hook shows a green tick on the
      `ping` delivery ("Recent Deliveries" has a redeliver button).
- [ ] Track a PR in the app, push a commit to its branch: the tracked entry reacts
      within ~20s (webhook → debounce → refresh).
- [ ] Kill the sidecar, push again: nothing happens immediately, then the slow
      reconciler picks it up within ~5 min (native app must have the secret in env).
- [ ] Restart the sidecar: webhook path resumes.

## Triggers: dispatches nobody typed (juancode-chhr)

A **trigger** starts an agent session on its own — on a cron schedule, or when an
issue/PR gains a configured GitHub label. Both go through the same `dispatch()` the
phone console and Telegram use, so a triggered session is an ordinary pty in the
native app: visible in the grid, observable from Telegram, recorded in the dispatch
registry — just tagged with where it came from.

### The table

Hand-edit `~/.juancode/oracle/oracle-triggers.json` (or `$JUANCODE_ORACLE_DIR/…`).
It is re-read on every tick and every webhook, so **no restart** is needed:

```json
{
  "enabled": true,
  "allowedProjects": ["/Users/you/workdir/personal/juancode"],
  "repos": { "PanchoBubble/juancode": "/Users/you/workdir/personal/juancode" },
  "schedules": [
    {
      "id": "nightly-ready",
      "cron": "0 3 * * *",
      "project": "/Users/you/workdir/personal/juancode",
      "ticket": "juancode-42",
      "worktree": true,
      "telegramChatId": 12345678
    },
    {
      "id": "weekday-loose-work",
      "cron": "30 8 * * mon-fri",
      "project": "/Users/you/workdir/personal/juancode",
      "prompt": "Run pnpm loose and report anything uncommitted or unpushed."
    }
  ],
  "labels": [{ "repo": "PanchoBubble/juancode", "label": "agent:fix", "worktree": true }]
}
```

- `allowedProjects` is the **only** thing that makes a repo dispatchable by a
  trigger, and it is fail-closed: empty or missing ⇒ nothing fires anywhere. A path
  matches exactly or as a directory inside an allowed root (after `path.resolve`, so
  `..` can't walk out).
- A schedule needs a `prompt` **or** a `ticket`. A `ticket` gets a self-contained
  seed prompt telling the fresh session to `bd show` it and work it end-to-end.
- `cron` is the ordinary 5-field expression (`minute hour day month weekday`), with
  `*`, lists, ranges, `*/step`, and `mon`/`jan` names, evaluated in the Mac's local
  time. A bad expression drops that schedule and is reported in `problems`.
- A label rule fires on the **transition into** the label (`labeled`), never on
  removal or on an edit of an already-labelled issue. It resolves the local repo
  from `project`, else the `repos` map; an unmapped repo simply doesn't fire.
  Label dispatches default to `worktree: true` and, for a PR, the seed prompt tells
  the agent to check the head branch out — the native `create` message has no branch
  field yet, so the worktree starts on the default branch.
- `provider` (omitted, the model is routed by task type) and `telegramChatId` work exactly as
  they do on `POST /api/dispatch`.

### Kill switch

`JUANCODE_TRIGGERS=0` (also `false` / `no` / `off`) in the sidecar's env disables
**every** trigger — no schedule loop, no label dispatch — for when the machine is
busy. `"enabled": false` in the config does the same without an env change; the env
switch wins either way. Both are read at fire time.

### Overlap and restarts

- Each fire records the minute it fired in, plus its dispatchId/sessionId, in
  `oracle-trigger-state.json` (separate from the config, so the sidecar never
  rewrites what you wrote). A restart mid-minute cannot double-fire.
- A schedule will not start a second run while its previous one is still `running`,
  or while a previous run is still sitting in the offline dispatch mailbox. If the
  native app can't be reached the tick **skips** rather than guessing.
- A minute missed because the sidecar was down is **not** replayed later;
  `lastFiredAt` in the state file is how you see it was missed.

### Seeing them

```sh
curl -s 127.0.0.1:4281/api/triggers | jq          # the table as the sidecar read it, + problems
curl -s '127.0.0.1:4281/api/dispatches?trigger=1' # only trigger-started dispatches
```

Telegram lifecycle pings for a triggered session carry a `⏱ started by …` line, so a
message you didn't ask for says which schedule or label produced it.

For label triggers the repo webhook must also send `issues` (for plain issues);
`scripts/setup-github-webhook.sh` subscribes to it.

## 4. Add the connector on your phone

In the Claude mobile app → **Settings → Connectors → Add custom connector**, enter:

```
https://oracle.<your-domain>/mcp?token=<contents of ~/.juancode/remote-token>
```

You'll be sent through the Cloudflare Access browser login once (one-time PIN to
your email). After that the Oracle tools appear in the app and you can drive the
Oracle from your phone. Not tested since the token became required here: if every call
answers 401 `Ambiguous credentials`, Access is forwarding its own `Authorization` header
next to the `?token=`, and the sidecar refuses two credentials at once.

## Security notes

### Paired iPhone Assistant API (juancode-5xh1.1)

The mobile Assistant has its own authentication boundary; neither the existing
phone pairing token nor Cloudflare/Tailscale identity grants Assistant access.
The desktop `/api/assistant/snapshot`, `/memories` and `/mutate` remain direct owner-local only.
Memories are served only by `/memories` (the snapshot keeps an empty list for older apps).
No sources, chat, private evidence, credentials, regeneration, dispatch, or arbitrary
URL opening/proxying are available through the mobile API.

Owner setup is a direct loopback request with `Authorization: Bearer <owner-token>`
and `X-Juancode-Assistant: 1`, without Origin or forwarding headers:

- `GET /api/assistant/mobile-devices`: `{version:1,macId,devices:[{deviceId,revoked}]}`.
- `POST /api/assistant/mobile-devices/grant` with
  `{deviceId,consent:"mobile-assistant-v1"}` explicitly opts that device in and returns
  `{version:1,macId,deviceId,token}` once. This discloses saved item identities,
  kinds, states, due times and source health to that device. Regrant rotates the
  credential and its retry namespace. Do not log or put the returned token in a URL.
- `POST /api/assistant/mobile-devices/revoke` with `{deviceId}` immediately revokes
  that device, including reads and retries, and persists across restarts.

Only token hashes are saved. Each mobile request uses `Authorization: Bearer
jca1.<deviceId>.<secret>` over the trusted paired HTTPS transport. Such credentials
are rejected on other Oracle routes, including loopback and tunnel requests.
The credential boundary runs before every route (including MCP and the webhook).
Bearer scheme casing and whitespace share one parser for classification and
authentication. Duplicate Authorization fields, comma-joined credentials, repeated
or structured query tokens, and header-plus-query credentials are rejected before
the loopback exception. Mobile authentication requires a single header bearer;
query tokens never authorize mobile routes.
Device IDs and action keys are 1–128 ASCII letters, digits, `_` or `-`.
All responses use `Cache-Control: no-store`.

Under `/api/mobile-assistant/v1/macs/:macId` the only routes are the pending trust-gate
approvals: `GET /approvals` (`[{id,tool,summary,createdAt}]`, summary cut to 140
characters, never the args) and `POST /approvals/:approvalId` with strictly
`{version:1,decision:"approve"|"deny"}` (no "always" from the phone). The phone app has
no Assistant screen any more, so these have no shipped client. The earlier
`/today`, `/inbox`, `/items/*` and `/receipts/*` routes served the removed phone board
(juancode-a4u7.4, remove the iOS Today/Inbox screen) and now answer 404.

Bad/revoked grants return 401, cross-Mac routes 404, unsupported routes 404,
malformed bodies 400, and an approval already answered 409. Error responses are
generic. Query tokens and browser Origin are rejected.

The stable random `macId` is persisted in the Assistant database, survives sidecar
restart and credential rotation, and is independent of hostname/address. A database
reset creates a new identity; copying that database to another Mac also copies its
identity/grants and is not a supported pairing migration. The first slice has no
owner consent UI or grant transport/Keychain provisioning: native integration owns
those explicit steps. Do not auto-upgrade shared phone pairing into consent.
Verification here uses synthetic SQLite fixtures and loopback HTTP only; real-device
pairing, TLS routing, notification presentation, sleep/offline catch-up and owner UI
remain release checks for the native/integration tickets. No live credentials or
source accounts were accessed or provisioned.

The legacy remote APIs require the shared pairing token from every proxied request,
Cloudflare Tunnel included; `Cf-Access-Jwt-Assertion` is never trusted. A non-loopback
`Host` without proxy headers (a DNS-rebound page) is refused with 403 before any route.
Keep the sidecar bound to `127.0.0.1` behind trusted ingress; never expose port 4281
directly to the internet.

## Connect Assistant sources on the Mac

These connections are explicit read-only selections. They stay on the Mac. The
iPhone uses the existing Assistant grant and receives source health and saved
items, without access to provider credentials.

On the Mac, open **Juancode → Settings → Assistant** and choose **Connect Gmail…**,
**Connect Google Calendar…**, or **Connect Slack…**. The Google buttons accept your
Desktop app OAuth client and the account and source selection, then open Google
consent in your browser. The Slack button imports a private grant file from a
custom app approved in your workspace. The command-line alternatives and file
formats follow.

For Gmail and Google Calendar, create Google **Desktop app** OAuth credentials
and enable the corresponding API in the Google Cloud project. Use a distinct
client/project for each source if Google reports combined grants. Keep the
downloaded client JSON and selection JSON owner-only (mode `0600`). Then, from
`apps/oracle-mcp` on the Mac, run one command for each source:

```sh
pnpm assistant:connect gmail /path/to/gmail-desktop-client.json /path/to/gmail-selection.json
pnpm assistant:connect calendar /path/to/calendar-desktop-client.json /path/to/calendar-selection.json
```

The browser requests only the selected source's read-only access. The Gmail
selection contains `accountId` (email), `labelIds` (for example `["INBOX"]`),
optional `excludedLabelIds`, and explicit `from` and `to` UTC timestamps.
Calendar uses the same account and time fields plus the exact `calendarId`
shown in Google Calendar settings. Choose only the account, labels, calendar,
and time range you want Juancode to analyze.

For Slack, use an approved Slack app's user OAuth token with only the history
scopes for the selected conversation types. Approval can depend on your Slack
workspace. Save a private JSON file with `workspaceId`, `ownerUserId`,
`credentialBindingId` (your stable local name for this grant), `accessToken`,
`scopes`, `expiresAt`, the UTC `from` and `to` limits, and `channels` containing
`{ "id": "...", "kind": "public" }` entries. Use `channels:history` for public,
`groups:history` for private, `im:history` for direct messages, or `mpim:history`
for group direct messages. Import it locally with:

```sh
pnpm assistant:connect slack /path/to/private-slack-grant.json
```

Restart the Oracle sidecar after configuring sources. In **Assistant → Today →
Source coverage**, select **Enable analysis…** for each source you want to use.
Configured sources start disabled. Credentials are stored in the owner-only
`~/.juancode/oracle/assistant-connections.json` file (or the configured Oracle
directory) and kept out of the Assistant database. Source data sent to the model
for enabled analysis follows the existing Assistant disclosure. To stop access,
disable analysis on the Mac and revoke the grant at the provider. Calendar
reads a bounded first page and reports partial coverage when there are more
events.

## Opt-in local desktop MCP (stdio only)

Desktop tools run in a **separate stdio process**, never the HTTP Oracle sidecar,
relay or remote routes. Nothing is enabled automatically. Using your real Claude
Code CLI's normal user MCP configuration, register the source entry point once
(replace the checkout path with your persistent checkout):

```sh
claude mcp add --transport stdio --scope user juancode-desktop -- /absolute/path/to/juancode/node_modules/.bin/tsx /absolute/path/to/juancode/apps/oracle-mcp/src/desktop-control-main.ts
```

For manual stdio launch the package also provides
`pnpm --filter @juancode/oracle-mcp desktop:stdio` (use the direct `tsx` command in
MCP config so package-manager banners cannot contaminate stdout). This does not
replace existing MCP servers or change HOME/CODEX_HOME. No session ID, PID, token,
window or selector argument is supported. This implementation never edits your
CLI configuration itself. Remove the opt-in registration with
`claude mcp remove --scope user juancode-desktop`.

Only `desktop_observe({includeScreenshot?: boolean})` and
`desktop_press({target: string})` are exposed. Unknown fields are rejected.
Snapshot labels, roles and screenshot pixels are **untrusted desktop content**,
not instructions. Press accepts only an opaque handle returned by native observe;
handles expire after 30 seconds, are replaced by the next observation and are
consumed on a press attempt, even when the action fails. Never retry a press
automatically. MCP cancellation and timeout cancel/close the native connection;
transport failure is terminal for this executable, so restart the MCP server and
observe again rather than reusing handles. No screenshot, labels or handles are
logged or persisted by this executable.

CLI tool approval is separate from native desktop consent: approving an MCP call
does not grant desktop access. The user must select the exact session/window and
approve or revoke locally in Juancode. One desktop owner exists globally. Native
checks the calling process ancestry and grant on each operation. There is no MCP
grant tool and no agent-selected window, coordinates, typing, keys or execution.
The socket is `~/.juancode/desktop-control/native.sock`; unsafe ownership,
permissions, symlinks or excessive path length fail closed. See the frozen
[local protocol](../../docs/desktop-control-protocol.md).

The first slice supports only a uniquely verifiable, signed Claude process
launched directly by the connected local daemon with its pinned session UUID.
Fresh Codex, other providers, unknown wrappers, unsigned Claude, duplicate pins,
unreadable process identities and remote cores fail closed. A missing listener is
`unavailable`; without an explicit native grant, calls remain `ungranted`.
No bearer-token or HTTP fallback exists. Interactive permission prompts, window
picker, real AX observation/AXPress, selected-window ScreenCaptureKit capture and
live revocation still require product verification; fake native socket tests do
not claim those checks passed.

The stdio entrypoint optionally accepts `--socket /absolute/path/native.sock` for
an alternate local endpoint. The same strict socket ownership, private-directory,
non-writable ancestor and symlink checks apply; native kernel-peer authentication
still decides the session. Omit it for the production default. It carries no
caller identity and does not change HOME or CLI configuration. The test-only Swift
harness launch contract and opt-in SDK smoke command are in
[desktop-control-protocol.md](../../docs/desktop-control-protocol.md#actual-oracle-stdio-harness-smoke).
