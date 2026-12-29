# juancode native (Swift)

Native macOS port of juancode (epic `juancode-u34`). The `juancoded` daemon
(`apps/juancoded`, Rust) owns the real ptys — claude/codex/opencode via `forkpty`,
env untouched — and this app is the SwiftUI shell on top of it plus the relay that
serves `:4280`, the one address the oracle sidecar and every remote client know.

There used to be a second core in here: an in-process Swift registry, server and
store, selected with `JUANCODE_CORE`. juancode-nqpm deleted it. What the sections
below still describe as "the core" is the daemon, and anything in this package that
reads like a core is either a shared model (`JuancodeCore`), the desktop-side mirror
of the daemon's rows (`JuancodePersistence`), or the relay (`JuancodeServer`).

## `JuancodeCore` — the node-pty replacement (`juancode-u34.2`)

Dependency-free Swift library mirroring the server's session layer. SwiftTerm and
the embedded server are _subscribers_ to this core (added in u34.3/u34.4), so the
core has no UI/server deps.

| Swift (`Sources/JuancodeCore`) | mirrors (`apps/server/src`)                    |
| ------------------------------ | ---------------------------------------------- |
| `PtyProcess`                   | node-pty (`forkpty` + `execvp`)                |
| `Session`                      | `session.ts`                                   |
| `SessionRegistry`              | `registry.ts`                                  |
| `CodexSessionDiscovery`        | `codexSession.ts`                              |
| `Providers` / `resolveBin`     | `providers.ts` / `resolveBin.ts`               |
| `PresetStore`                  | new in `spawnPreset` — no server ancestor      |
| `ActivityDetector`             | `activityDetector.ts`                          |
| `Scrollback`                   | `scrollback.ts`                                |
| `Protocol` (models)            | `protocol.ts`                                  |
| `SessionStore` (seam)          | `db.ts` surface — in-memory now, GRDB in u34.5 |

### Session presets (`spawnPreset`)

A `create` may name a **preset**: a per-session instruction set, selected by name.
Presets live in juancode's own directory — `~/.juancode/presets` (or
`<JUANCODE_DATA_DIR>/presets`, or `JUANCODE_PRESET_DIR` outright) — never inside a
CLI's config.

One name, three mechanisms, because the CLIs share nothing here:

| Provider | Flag | What it does |
| -------- | ---- | ------------ |
| claude   | `--append-system-prompt <body>` | Appends the body of `<name>.md`. The only true append, and the only one where juancode supplies the prose. |
| codex    | `--profile <name>` | Layers `$CODEX_HOME/<name>.config.toml`, a file the **user** wrote. |
| opencode | `--agent <name>` | Selects an agent the **user** defined. Note this *replaces* the prompt rather than appending. |

That asymmetry is what keeps presets inside the prime directive: for the two CLIs
that own the concept we select what the user already configured, and we never author
a CLI's config. Only claude, which has no such concept, takes prose from us — through
a flag built for exactly that.

The name is validated against an allowlist (`[A-Za-z0-9]` then `[A-Za-z0-9_-]`, ≤64)
rather than escaped, because it reaches both a filesystem path and an argv slot: that
rejects `../` traversal out of the preset directory and a leading `-` the CLI would
read as a flag. A name that cannot be resolved is answered with `error` and no
session — a preset the client asked for and the core dropped is indistinguishable
from one it applied. Bodies are capped at 32 KiB so an oversized prompt is a clear
refusal rather than an `E2BIG` from `execve` surfacing as a session that would not
start. All three flags are per-invocation, so the preset rides on `--resume` too.

### Key invariants

- **Env fidelity by construction.** `PtyProcess` spawns via `forkpty` + `execvp`,
  inheriting `environ` verbatim — no shadow HOME/CODEX_HOME, no envp built. The
  prime directive holds with no careful copying. The single exception is an explicit
  per-spawn overlay (`ProviderSpec.spawnEnv`), used only for a knob a CLI exposes
  solely as an env var: opencode's opt-in `OPENCODE_PERMISSION` bypass, which has no
  TUI flag. With an overlay the child execs via `execve` on a merged copy of the
  parent's environment; with none (claude, codex, every non-bypass session) it takes
  the untouched `execvp` path.
- **A missing CLI is refused, not spawned.** `locateBin` reports when no probe found
  the binary, so `Session.create` throws `cliNotFound` naming the provider instead of
  handing back a session whose child already died in `execvp` (juancode-meqj).
- **fork() safety.** All C strings are built in the parent _before_ `forkpty`; the
  child calls only async-signal-safe `chdir`/`execvp`/`_exit`. (fork in a
  multithreaded process can't safely `malloc`.)
- **Fan-out.** `Session.subscribeOutput(replay:)` is the seam every consumer uses;
  late subscribers get a scrollback replay, exactly like the WS layer on reattach.
- **Reliable lifecycle.** Exit is detected by a dedicated `waitpid` thread (no
  kqueue/EOF races); `terminate()` sends graceful SIGTERM + closes the master,
  then a SIGKILL backstop after 200ms for children that defer SIGTERM.

### Seams for later tickets

- `SessionStore` — write-path persistence used by `Session`. Default
  `InMemorySessionStore`; the SQLite store lands in `JuancodePersistence` (below).
- Title/usage polling (u34.6) plug in via `SessionEnvironment`.

## `JuancodePersistence` — SQLite store (`juancode-u34.5`)

GRDB-backed `PersistentStore` (a faithful port of `apps/server/src/db.ts`).
Persists session metadata + capped scrollback, GitHub-PR-style inline diff
comments, cached 'Review with Claude' results, and an **FTS5** full-text index
over titles + scrollback — so history and search survive app restarts.

| Swift (`Sources/JuancodePersistence`) | mirrors (`apps/server/src`)                      |
| ------------------------------------- | ------------------------------------------------ |
| `GRDBStore`                           | `db.ts` (`sessionDb` + `commentDb` + `reviewDb`) |

- **Schema-compatible** with the Node `juancode.db`: scrollback is TEXT (a lossy
  UTF-8 view of the raw pty bytes), so the same data dir is readable by either
  implementation. Replay stays faithful because trimming happens on byte
  boundaries upstream (`Scrollback`).
- The only target that depends on GRDB; `JuancodeCore` stays dependency-free.
  `RustCoreClient` holds one `GRDBStore` as the desktop-side mirror of the daemon's
  session rows — the sidebar, the search index and the retention cap read it.

## `JuancodeServices` — what is left to port (`juancode-u34.6`)

Once the 1:1 Swift `Process` ports of the old server's shell-out + parse modules.
Foundation + `JuancodeCore` only, no server or UI deps. Every shell-out goes through
`ProcessRunner` (an `execFile` replacement that inherits the environment verbatim —
the prime directive), which lives in `JuancodeCore` since juancode-idza: it is not a
port question, and `JuancodeClient` calls it too.

`ls Sources/JuancodeServices` is the answer to "what is left to port", and it is
nearly empty: juancode-nqpm took `Git`, `WorktreeDeps`, `GhPoll`, `PrTrackClassifier`,
`LiveEnvironment` and `ReviveSession` out with the Swift core, because each of them
existed to serve it and the daemon has its own. What is left is two files with one
desktop caller each — `OracleMailbox` and `ResumeGrid` — waiting on juancode-idza to
move them to `JuancodeDesktop`.

## `JuancodeDesktop` — desktop-local logic (`juancode-rr6m`)

The non-UI half of features that only ever run where the SwiftUI app runs. Nothing
here has a Rust counterpart in `apps/juancoded`, and nothing here is meant to get
one — these are the app's own features, not core concerns the daemon happens not to
have reached yet.

| Swift (`Sources/JuancodeDesktop`)   | what it is                                          |
| ----------------------------------- | --------------------------------------------------- |
| `Status` / `StatusPresentation`     | MCP + auth health per provider, and its colour map   |
| `Beads`                             | `bd` reads for the Issues panel and the Oracle dock  |
| `Linear` / `LinearIssueTracker`     | Linear issue reads + the "track this issue" tracker  |
| `SettingsAI`                        | AI-assisted settings patching (the Settings sheet)   |
| `RecurringTask`                     | interval scheduling math; retired by `juancode-52e8.10` |
| `SessionTemplate` / `PromptTemplate`| the session launcher and ⌘K prompt palette presets   |

**`JuancodeApp` is the only target allowed to depend on this.** That is the point of
it being a target: `ls Sources/JuancodeServices` has to stay an honest answer to "what
is left to port to the Rust core" (`juancode-52e8.14`), and a desktop-only feature
sitting in there makes it a lie. Adding `JuancodeDesktop` to `JuancodeServer` or
`JuancodeClient` is the mistake the split exists to make impossible.

Usage carries two different things (juancode-lncw). `inputTokens`/`outputTokens`/cache
and `costUsd` are cumulative — what the session has spent. `contextTokens` /
`contextWindow` are the newest turn's occupancy of the model's context window — what
is about to run out — so they are replaced on each turn, never summed, and a
compaction visibly drops them. Both the per-MTok prices and the window sizes come
from `ModelPricing` in `JuancodeCore`: the transcript seam is the only place a raw
model id appears, so the table lives beside it rather than in the sidecar, which only
relays the figures it is handed. The oracle sidecar turns a context/spend threshold
crossing into a Telegram ping off the `sessionMeta` frames it already receives (see
`apps/oracle-mcp/src/usage-alerts.ts`) — no new wire message, nothing in a request path.

opencode is the one provider whose history isn't JSONL on disk: its sessions, titles,
token/cost totals and message parts all live in `~/.local/share/opencode/opencode.db`,
which `OpencodeStore` reads **read-only** (per-call connection, so a live opencode's WAL
writes are always visible). Two consequences worth knowing: its resumable id only exists
once the first message is sent (not at TUI boot), so discovery polls for 15 minutes to
match `recoverCliSessionId`'s window; and its cost figure is opencode's own accounting
rather than our per-model estimate. Point `JUANCODE_OPENCODE_DB` at a fixture to test
against one.

## `JuancodeServer` — the `:4280` relay (`juancode-u34.3`, `juancode-bse5`)

A Hummingbird 2 server that answers the one address the sidecar and every remote
client know. It is a relay, not a core:

- **`/ws` is forwarded verbatim to the daemon.** The daemon owns the ptys, so it is
  the only thing that can answer `input`, `create` or `subscribeScreen`.
- **The REST session reads are answered here**, from the desktop's mirror of the
  daemon's rows, because the daemon does not serve them at all. Everything else
  answers 501 with the reason rather than a silent empty body.

| Swift (`Sources/JuancodeServer`) | role                                                              |
| -------------------------------- | ------------------------------------------------------------------ |
| `WireProtocol`                   | the wire (`ClientMessage`/`ServerMessage` Codable); the TS mirror is `apps/oracle-mcp/src/native-events.ts` |
| `CoreProxyServer`                | the relay itself: the `/ws` forward, the mirror-backed REST, `/api/health` |
| `ServerSupport`                  | `APIError`, the JSON response helpers, the `ResponseEncodable` conformances |

This target used to hold a whole second server — `AppState`, `WebSocketConnection`,
`PrTrackingEngine`, the screen streamer, the REST routes — over an in-process
registry. juancode-nqpm deleted all of it. The three files above are what the daemon
path was always running on.

`juancode-serve` (`Sources/Serve`) boots the same relay with no GUI, so `:4280` keeps
answering with the desktop closed (juancode-eko6).

### `POST /api/sessions/:id/wait` — block on a condition (`juancode-9umy`)

The primitive that replaces sleep-and-poll for anything scripted against a
session. Body: `{"text": "..."} | {"idleMs": 2000}` (mutually exclusive), plus an
optional `timeoutMs` — `idle`/`timeout` take the string spellings `500ms`, `2s`,
`1m`, `4h`, `1d`; the default bound is 30s and the ceiling is 1d.

```
curl -XPOST localhost:4280/api/sessions/$ID/wait -d '{"text":"esc to interrupt","timeout":"2m"}'
{"outcome":"matched","waitedMs":4210}
```

`outcome` is one of `matched`, `timed_out`, `session_exited`, `session_gone` —
four cases a caller branches on without matching a message (a `session_gone`
answer also carries HTTP 404). Text is matched on `SessionTerminalModel`'s parsed
grid, both as separate lines and flowed back at full width, so a line the
terminal wrapped still matches and no escape sequence can split one; rows that
scrolled off between polls are searched too. `idleMs` means no pty output for
that window — deliberately NOT the provider heuristic (`ActivityDetector`), which
answers a different question.

### Phone access over Tailscale (`juancode-3aq8.3`)

Both servers stay bound to `127.0.0.1`; `tailscale serve` publishes them on your
tailnet only (not Funnel):

```sh
tailscale serve --bg --https=443  http://127.0.0.1:4280   # relay (/ws + REST)
tailscale serve --bg --https=8443 http://127.0.0.1:4281   # oracle sidecar
tailscale serve status                                    # check; `tailscale serve reset` undoes
```

Use HTTP mode as above, never `--tcp`: the servers spot a remote client by the
proxy headers `tailscale serve` adds (`X-Forwarded-For`, `Tailscale-*`) or a
non-loopback Host, and a raw TCP forward would look local. Remote clients must
send the pairing token from `~/.juancode/remote-token` (minted on first launch,
`0600`) as `Authorization: Bearer <token>` or `?token=<token>`; loopback clients
(the app, the sidecar, scripts) need none. Settings → Phone shows a QR
(`juancode://pair?server=…&oracle=…&token=…`) for the iOS app. Delete the file
and relaunch both to rotate it.

The relay, the daemon and the sidecar also refuse (403) any request whose `Origin` is
not exactly the address it was served on, so a web page cannot drive sessions. Native
clients send no `Origin`. A new proxy in front of these ports must keep the public
`Host` and set `X-Forwarded-Proto` and `X-Forwarded-For`, as `tailscale serve` and
`cloudflared` do.

The daemon's TCP port and the sidecar also refuse (403) a `Host` that is not loopback,
which is how a DNS-rebound page looks; the sidecar takes a public `Host` only with
proxy headers, and then asks for the token. The daemon's Unix socket takes any `Host`.

## `JuancodeApp` — the SwiftUI shell (`juancode-u34.4`)

The native app (`swift run juancode`): the local shell AND the host of the relay.
The local UI and every remote client read the same daemon — the UI over this
process's `RustCoreClient` socket, remote clients over the relay's `/ws`.

| Swift (`Sources/JuancodeApp`) | role                                                                                               |
| ----------------------------- | -------------------------------------------------------------------------------------------------- |
| `JuancodeApp` (`@main`)       | connects to the daemon (refusing to launch if it cannot), starts the relay in the background       |
| `AppModel`                    | observable bridge to the registry/store (sessions, activity, create/reactivate/delete)             |
| `RootView` / `SidebarView`    | `NavigationSplitView` sidebar + session detail                                                     |
| `SwiftTermLive`               | SwiftTerm `TerminalView` fed by `Session.subscribeOutput` (replay + live); keystrokes/resize → pty |
| `GhosttyLive`                 | libghostty (GPU) counterpart of `SwiftTermLive` over the same seam; see _Terminal backend_ below   |
| `NewSessionView`              | provider + cwd + accept-all + worktree → `registry.create`                                         |

Core shell shipped: sidebar with live activity dots, session view,
new-session + reactivate + delete.

### Terminal backend — two surfaces, one seam (`juancode-gq9`)

Live panes render through one of two interchangeable surfaces. The architecture is the
same either way: _we_ own the pty. libghostty runs as a host-driven backend via
`InMemoryTerminalSession` — pty output is pushed in with `receive(_:)`, keystrokes
come back through the `write` callback, and grid changes arrive on the resize
delegate → our SIGWINCH. Ghostty spawns no process of its own.

`TerminalBackend.shared.useGhostty` picks the surface at every call site
(`RootView` main session, `BottomTerminalPanel` shell):

- **default** → `GhosttyLive` / `GhosttyEphemeral`, always GPU
- toggled off → `SwiftTermLive` / `SwiftTermEphemeral`, with the Metal path
  (`TerminalRenderer`) also on by default and CoreGraphics one toggle away

It is a **Settings → Terminal** toggle, persisted in UserDefaults, `@Observable` so a
flip re-runs the pane bodies: visible panes swap surface immediately and replay their
scrollback. Both defaults are GPU paths, so a fresh clone gets the fast surface without
visiting Settings; a first launch can opt out with `JUANCODE_GHOSTTY=0` /
`JUANCODE_SWIFTTERM_METAL=0`. `EditorOverlay`'s ephemeral pty is SwiftTerm-only.

Ghostty was demoted from default in a7ce9f1 (2026-07-09) over a main-thread deadlock:
libghostty 1.2.x wrote to the surface synchronously on the calling thread, and several
panes attaching at once wedged the app on a Zig futex (juancode-d89, filed as
`libghostty-spm#28`). Upstream fixed it in 1.3.0 by queueing those writes per session,
the dependency floors at 1.3.2, and it is the default again as of 2026-07-31 — it's the
surface this app is developed against. SwiftTerm's Metal path leads for the same reason:
upstream fixed its glyph drift in 1.14 (13732b7) and `Package.swift` floors at 1.15.

### Panels (`juancode-5za`, shipped)

The `apps/web` panels are now ported to SwiftUI, keyed per work dir off `AppModel`
(`beadsByCwd` / `prsByCwd`):

| `Sources/JuancodeApp`         | role                                                                                                      |
| ----------------------------- | --------------------------------------------------------------------------------------------------------- |
| `ChangesPanel`                | git diff with vim-like syntax highlighting + click-drag line-range inline comments + 'Review with Claude' |
| `IssuesPanel`                 | interactive bd/beads issues per folder (grouped via `BeadsGrouping`); `workOnIssue` dispatches a session  |
| `BottomTerminalPanel`         | per-workdir shell terminal, VS Code-style tabs + split                                                    |
| Session header terminals     | session-owned shell tabs, resizable side-by-side or stacked splits with the agent, editor, or another shell |
| `SearchPanel` / `StatusPanel` | FTS5 scrollback search; MCP/auth status                                                                   |
| `EditorOverlay`               | in-app file editor modal (ephemeral pty)                                                                  |
| `RootView`                    | tabbed right-side panel switching Changes/Issues, docks the bottom terminal                               |
| `DispatchGraphPanel`          | read-only DAG of the work in flight: ticket → dispatch → session → branch → PR/CI (`DispatchGraph`)       |

## Oracle — global orchestrator (`juancode-wjg`)

A persistent global helper, independent of the focused session/workdir. Its chats
live in the sidebar's Assistant group and open in the main pane (⌃Space opens the
last one). Two surfaces:

- **Issues** — a global bd tracker living in its own control dir
  (`~/.juancode/oracle`, a git repo with a `.beads` tracker, prefix `oracle-`). It's
  just another cwd, so the existing `getBeads(cwd)` reads it unchanged — no `--db`
  plumbing. Each item offers **Dispatch…** (spawn an agent in a project) and **Ask
  Oracle**.
- **Chat** — a real pinned `claude` session (cwd = the control dir, so it gets
  native bd access + reads `AGENTS.md`). Identified by its unique cwd and listed in
  the sidebar's Assistant group, not under a project; restored across launches.

| `Sources/…`                     | role                                                                                                                                                                                              |
| ------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `JuancodeServices/Oracle.swift` | control-dir bootstrap (`git init` + `bd init`), the `dispatch.jsonl` mailbox (append/tail with offset + partial-line safety), the `state.json` snapshot, and the agent's `AGENTS.md` instructions |
| `JuancodeApp/OracleModel.swift` | owns the agent session, tails the mailbox to spawn project agents, keeps `state.json` fresh, exposes the global tracker                                                                           |

**Dispatch bridge.** Rather than scraping a TUI pty stream, the Oracle agent (and
the app) append one `OracleDispatch` JSON line to `dispatch.jsonl`; the app
tails it and turns each line into a real session via `AppModel.create` (reusing
worktree isolation). Deterministic, observable, and faithful — the agent uses its
normal file tools, no new network surface. The mailbox doubles as the sidecar's
**durable offline queue**: the app persists its consumed byte offset
(`dispatch.offset` / `ask.offset`), so lines queued while it was down replay
exactly once on launch, and a `dispatchId` ledger (`dispatch-processed.json`)
dedupes lines that also arrived live over the WS `create` path. Every dispatch
outcome — including a rejected path — is appended to `dispatch-results.jsonl` for
the sidecar to relay. Set `JUANCODE_ORACLE_DIR` to relocate the control dir
(tests do).

## Run

Requires macOS 14+, a Swift 6 toolchain (Xcode 16 / recent Swift), and
`claude`/`codex` on your `PATH` and authenticated (the app spawns the real CLIs —
tests don't need them, they use a fake resolver).

### The app (recommended)

```sh
cd apps/native
scripts/dev-app.sh               # build + run the SwiftUI app in the foreground
```

Run the app through `scripts/dev-app.sh`, **not** `swift run juancode`. The script
wraps the binary in a minimal `.app` bundle and execs the inner binary straight
from your terminal. That matters for two reasons:

- **Bundle identity.** A bare SPM executable has no bundle, so macOS file panels
  (`NSOpenPanel` / SwiftUI `.fileImporter`) hang and the Dock icon is flaky.
- **Env fidelity (the prime directive).** Exec'ing the binary from your shell (not
  via Finder/`open`) hands the app your full environment — `PATH`, MCP config, keys
  — which `claude`/`codex` must inherit. Launching via `open` would give it
  launchd's stripped environment and break that.

Useful knobs:

```sh
JUANCODE_CONFIG=release scripts/dev-app.sh   # optimized build
JUANCODE_SWIFTTERM=1     scripts/dev-app.sh   # SwiftTerm terminal backend (default is GhosttyKit)
JUANCODE_ORACLE_DIR=…    scripts/dev-app.sh   # relocate the Oracle control dir
scripts/dev-app.sh --print-bin               # build + assemble, print the inner binary path, don't exec
```

### Rebuild and relaunch on save (`pnpm dev:app`)

```sh
pnpm dev:app                          # from the repo root, in a normal terminal
JUANCODE_CONFIG=release pnpm dev:app  # same, optimized (incremental, no WMO)
```

Watches `Sources/**` and `Package.swift` (FSEvents via node's recursive `fs.watch`,
no fswatch needed), debounces saves by 1s, and rebuilds with `dev-app.sh --print-bin`.
A successful build quits the app this loop launched (SIGTERM by pid, SIGKILL after
10s) and starts the new bundle as a child of your terminal, so it keeps your env just
like `dev-app.sh`. A failed build prints the `error:` lines and leaves the running app
alone. Saves that land mid-build fold into one follow-up build.

- **It never touches the daemon.** The build runs with `JUANCODE_DAEMON=off`, so
  `juancoded.sh ensure` is skipped: nothing is built, started, claimed or reaped. The
  app adopts whatever daemon is running (normally launchd's), so sessions survive
  every relaunch. If nothing answers on `:4290` it warns and carries on.
- **Quit the running juancode first.** It refuses to start while another instance is
  up, since it only stops apps it launched and two would fight over `:4280`. Run it
  outside juancode: quitting the app ends any terminal hosted inside it.
- **Ctrl-C leaves nothing behind.** `scripts/watch-app.sh` holds a
  `kill 0` trap over the watcher, the build and the app.
- Test seams: `JUANCODE_APP_BIN` (a stand-in app, as for `dev-app.sh`) and
  `JUANCODE_WATCH_BUILD` (a stand-in build command whose last stdout line is the binary).

### Starting the Rust daemon

Everything about the daemon is reachable from the repo root, and nothing needs `cargo
run -p juancoded` in a terminal you then cannot close:

```sh
pnpm daemon:status                       # what is running, who owns it, is it stale
pnpm daemon:restart                      # onto the current build (ends its ptys, asks first)
pnpm daemon:stop                         # end it (asks first)
pnpm daemon:agent install                # keep it running across app quits, logout and reboot
pnpm daemon:agent status                 # installed? loaded? running? on whose checkout?
scripts/dev-daemon.sh …                  # the same thing without pnpm
```

`scripts/dev-daemon.sh` forwards to `apps/native/scripts/juancoded.sh` (lifetime) and
`apps/native/scripts/juancoded-agent.sh` (the LaunchAgent). You do not need any of
them for an ordinary terminal launch: the launch script starts a daemon itself and
reaps it when the app exits.

### The daemon's lifetime

`juancoded` is a separate process — and nothing used to own its lifetime. It drifted to `PPID 1` and every later app launch silently
reconnected to it: an older build, with the environment it had been started with. The
app's session list is a mirror of what that daemon reports, so it looked authoritative
while being hours stale, and a `JUANCODE_SESSIONS_PER_PROJECT` set on the app's launch
line pruned nothing because the daemon never saw it.

**The invariant now is: after a launch, the daemon is from the current source and is
younger than the app.** `scripts/dev-app.sh` gets there with two rules.

1. **Always rebuild.** `cargo build` runs before the daemon starts, in the profile
   `JUANCODE_CONFIG` selects. Cargo does the change detection and no-ops when nothing
   moved; a build failure **fails the launch** rather than falling back to the binary
   from last time, because that stale binary is the entire bug.
2. **A launch that starts a daemon owns it, and reaps it on exit.** A trap on
   `EXIT`/`INT`/`TERM`/`HUP` tears it down on a normal quit, a Cmd-Q, a Ctrl-C, a
   closed terminal window and a crash alike, by the exact recorded pid — never a
   blanket `pkill juancoded`, which would end another checkout's daemon and its ptys.
   Teardown is `SIGTERM`, a grace period (`JUANCODE_DAEMON_GRACE`, default 10s) so the
   store flushes, then `SIGKILL`.
3. **The daemon enforces rule 2 from its own side.** A trap cannot fire in a shell that
   was `SIGKILL`ed, and macOS has no `PDEATHSIG`, so the launch hands its pid to the
   daemon at spawn (`JUANCODE_OWNER_PID`) and the daemon ends **itself** once that pid
   has been gone for `JUANCODE_OWNER_GRACE_SECONDS` — default **120s**, deliberately
   generous because this countdown only ever runs after a bad death, and a short one
   would end live ptys during a legitimate relaunch. It goes out through the same
   orderly path as `SIGTERM`, so the store is flushed either way. A relaunch that
   claims the daemon inside the window cancels the countdown.

   Rule 3 only ever applies to a daemon somebody **claimed**. An unowned one —
   `cargo run -p juancoded`, or one you are keeping alive on purpose — is never handed
   an owner, so its watchdog is inert and it outlives everything. Ownership is declared,
   never inferred from "it happens to be on my port".

**The cost, plainly: live agent sessions no longer survive quitting the app.** That is
the trade for never being able to read a stale mirror.

A daemon this launch did **not** start is foreign. It is neither adopted nor killed —
the script says so loudly and the boot handshake flags it on screen. Ending somebody
else's daemon ends somebody else's ptys, so that is always an explicit command:

```sh
scripts/dev-app.sh --daemon-status    # what is running, who owns it, does it match the checkout
scripts/dev-app.sh --stop-daemon      # end it, after confirming
scripts/dev-app.sh --restart-daemon   # end it, then start a fresh unowned one
```

(One exception to "foreign": a daemon whose owning launch is gone — killed with
`SIGKILL`, so its trap never ran — reads as unowned, and a launch claims it if the
build matches. Otherwise a crashed launch would strand the daemon forever.)

Whatever happens, the app says so: the daemon reports its build, boot time and
effective retention on the `serverInfo` handshake, and a mismatch shows in the core
badge as `rust · stale`, with the full reason in the badge popover and Settings →
Core. **Retention in particular is daemon-scoped** — `JUANCODE_SESSIONS_PER_PROJECT`
is read once, at daemon start, so setting it on an app launch line changes nothing
until the daemon restarts, and the badge now says exactly that. It says it for an
**unset** variable too: unset is not "no opinion", it is the shared default of keeping
everything, so a daemon still pruning under an older default is reported rather than
hidden behind the app's own assumption.

The handshake carries the lifetime too: `serverInfo.daemon` reports `ownerState`
(`owned` / `orphaned` / `unowned`), `ownerPid` and `ownerGraceMs`, so "nothing will
ever end this daemon" is something the app can say rather than something you find out
two hours later in `ps`.

### Sessions that survive quitting the app

The default trade is stated above: a launch owns the daemon it starts, so quitting the
app ends its live ptys. `JUANCODE_DAEMON_PERSIST=1 scripts/dev-app.sh` buys that back
**by name**. The daemon is started unowned on purpose — no owner pid, grace 0, so
neither the trap nor the watchdog can arm — and `juancoded.sh` writes `managed=persistent`
plus the intent into the ownership record. Later launches, persistent or not, connect to
it and never claim it; `juancoded.sh status` opens with `mode: SURVIVES app quits`
instead of `owner: nobody`; and the handshake carries `ownerManaged` (`persistent` or
`launchd`), which the core badge shows as `rust · persists` with the daemon's build in
the tooltip.

The mode makes nothing quieter. The daemon is still built and stamped before it starts,
and a persistent one the checkout has moved past is still shouted about on every launch
and still reads `rust · stale` — staleness wins the badge when both apply. It is only
the reaping that is opted out of. An *undeclared* unowned daemon outlives the app too,
and is deliberately NOT reported as persistent: that one is the accident this whole
area of the code exists to name.

`apps/native/scripts/daemon-lifecycle-check.sh` is the proof, against real processes —
scenario 5 launches, quits, relaunches and quits again, and the daemon and its ptys are
still there.

`scripts/dev-app.sh --print-bin` is the one path that cannot reap: it ends the moment
it prints the path, so it starts the daemon **unowned** — no trap and no watchdog — and
tells you to stop it yourself. The next full `dev-app.sh` claims that daemon if the
build still matches, and claiming it also arms its watchdog.

### Keeping the daemon across logins (the LaunchAgent)

`dev-app.sh` only covers a terminal launch. Launch from the Dock, or log out and back
in, and nothing starts the daemon: the app comes up on the **Swift** core with an
unreachable-daemon reason in the badge. `apps/native/scripts/juancoded-agent.sh`
installs a LaunchAgent — label `com.juanone.juancoded`, plist in
`~/Library/LaunchAgents`, logs in `~/.juancode/logs/juancoded{,.error}.log`, matching
the `com.juanone.beads-dolt` agent already on this machine — that closes that gap.

```sh
pnpm daemon:agent install    # write the plist, bootstrap the job, report what came up
pnpm daemon:agent status     # installed? loaded? running? whose checkout? what build?
pnpm daemon:agent restart    # onto the current build — ENDS ITS PTYS, asks first
pnpm daemon:agent stop       # stop it; it returns at the next login
pnpm daemon:agent uninstall  # bootout + remove the plist (ends its ptys, asks first)
```

**It runs `juancoded.sh serve`, not the binary.** launchd hands a job
`PATH=/usr/bin:/bin:/usr/sbin:/sbin` and about six variables — measured on this machine
from `launchctl print`. This daemon **spawns claude/codex/opencode**, so that
environment is not cosmetic: it is the prime directive broken. `serve` therefore
re-execs itself through `$SHELL -lic` and lets the daemon inherit that (61 variables
and the real `PATH` here, versus 6). `-lic` and not `-lc` for the reason already
measured for the app's own import in `JuancodeCore/LoginEnvironment.swift`: the keys
and tool dirs come from `.zshrc`, which only `-i` sources. It costs 1.5-5s, once per
start.

**Nothing restarts it because the build moved on.** Restarting the daemon ends every
pty it owns, so a supervisor that helpfully restarted after a `cargo build` would
silently kill five running agents. So `serve` never builds; a launchd daemon on an
older build than the checkout is **warned about on every app launch and left running**
(the `launchd` case in `juancoded.sh`'s `cmd_ensure`, and the `staleBuild` warning in
the core badge); and moving it onto a new build is `pnpm daemon:agent restart`, which
counts the live sessions and asks. `juancoded.sh restart` and `dev-app.sh
--restart-daemon` both refuse a launchd-managed daemon and send you there.

What each plist key does:

| key                            | on a crash              | at logout                        | on `launchctl stop`         |
| ------------------------------ | ----------------------- | -------------------------------- | --------------------------- |
| `RunAtLoad`                    | —                       | starts again at the next login   | —                           |
| `KeepAlive.SuccessfulExit`     | restarts (nonzero exit) | —                                | stays stopped (exits 0)     |
| `ThrottleInterval` 10          | floor on the retry rate | —                                | —                           |
| `ExitTimeOut` 30               | —                       | 30s to flush SQLite before KILL  | 30s to flush before KILL    |
| `ProcessType` `Interactive`    | —                       | —                                | not background-throttled    |

`gui/<uid>`, not `user/<uid>`: it is an Aqua agent, so it goes at logout with the
session whose ptys it holds, and comes back at login.

**The plist names one checkout.** There is one agent per machine and its
`ProgramArguments` carry the absolute path of the checkout that installed it, so
`status` says so when you are standing in a different worktree, and `install` from
another worktree asks before repointing it.

`scripts/daemon-lifecycle-check.sh` is the end-to-end proof, on its own port (4390) and
its own data dir so it cannot touch anything real: it launches and quits (no daemon
left), launches and `SIGKILL`s the launch (the daemon self-exits), and starts a foreign
daemon then launches and quits over it (it survives, and never self-exits, because
nobody claimed it), and marks a daemon `managed=launchd` and stale and checks the
launch neither claims nor reaps nor restarts it. A sleeper stands in for the app — the lifetime is a contract
between the launch shell, `juancoded.sh` and `juancoded`, and the real app would need a
window server and would fight the running instance for `:4280`.

### Other targets

```sh
swift test                       # unit + integration (core + persistence + services + server)
swift run juancode-smoke claude  # smoke the core against the real claude CLI
swift run juancode-serve         # boot the :4280 relay (headless) against the daemon
```

With `juancode-serve` running, the oracle sidecar (`pnpm dev:oracle`) can connect
to its `/ws` on `:4280` to bridge sessions to Telegram / the phone console.

(`swift run juancode` does build and launch the app, but without the `.app`
wrapper — expect hanging file pickers and a flaky Dock icon. Use `dev-app.sh`.)

#### Swift Testing suites on a Command Line Tools-only host

XCTest is absent without Xcode, but Swift Testing suites run from a scratch SwiftPM
package: either symlink the needed `Sources`/`Tests` files into it, or (cheaper) add
`.package(path: "<repo>/apps/native")` and test targets depending on its products
(`JuancodeCore`/`Server`/`Desktop`), symlinking only the test files (`@testable` works on
products in debug). With `F=/Library/Developer/CommandLineTools/Library/Developer/Frameworks`:

```sh
swift test -Xswiftc -F$F -Xlinker -F$F -Xlinker -rpath -Xlinker $F \
  -Xlinker -rpath -Xlinker /Library/Developer/CommandLineTools/Library/Developer/usr/lib
```

### Native agent notifications

Choose **View → Enable Native Notifications…** and allow notifications in macOS.
Questions and permission prompts from background sessions show a time-sensitive
banner with a sound. Click the banner to open the session and answer. The session
you are watching is suppressed; other sessions can notify while the app is active.
**View → Turn-End Notifications** controls both question and completion alerts.
If permission was previously denied, **Enable Native Notifications…** opens macOS
notification settings. Native banners require the bundled app (`dev-app.sh` or the
packaged `.app`); bare `swift run` uses the Dock bounce instead.

### Terminal tabs within a session

Use the **+ rectangle** menu in the session header to open a **New Terminal Tab**
in that session’s working directory, or choose **New Terminal Side by Side** /
**New Terminal Stacked** to open a shell beside the selected tab. Right-click an
existing terminal tab to split it with the selected tab. Drag the divider to resize;
the split button returns to a single tab. **⌃Tab** cycles the session’s tabs.

Tabs keep their shells running when hidden or when switching sessions. Closing a
terminal tab stops its shell; deleting a session closes its terminal tabs. These
shells use the daemon’s normal terminal service and inherited environment. The
folder-shared bottom terminal panel remains available with **⌃T**.
