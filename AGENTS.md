# AGENTS.md

## What juancode is

A **native macOS harness** for running the real `claude` (Claude Code), `codex` and
`opencode` CLIs, with a Node **Telegram/phone sidecar** for remote steering. Unlike
t3code, it does **not** reimplement the agents or their MCP plumbing — it spawns the
genuine CLI binaries in a pseudo-terminal with the user's environment inherited
untouched. That means user-scope MCP servers (`~/.claude.json`), account connectors,
`~/.codex/config.toml`, `~/.config/opencode/opencode.json`, and project `.mcp.json` all
load exactly as they do in a normal terminal. Preserving that faithfulness is the core
value of this project — never inject a shadow `HOME`/`CODEX_HOME` or override
`mcpServers`. The one sanctioned exception is a per-spawn env entry a CLI offers no flag
for (opencode's opt-in `OPENCODE_PERMISSION` bypass), set only when that session asked
for it.

## Stack

- **`apps/native`** (primary surface): Swift / SwiftUI macOS app — the shell, plus the
  relay that serves `:4280` over WebSocket + HTTP to the oracle sidecar and any remote
  client. It does not own the ptys: juancode-nqpm deleted the in-process Swift core, so
  the app connects to the daemon like every other client and refuses to launch without
  one. See [apps/native/README.md](./apps/native/README.md).
- **`apps/juancoded`**: the Rust core (`juancoded`), a separate daemon that owns the real
  ptys (`forkpty`), the VT grid, the session store and the tracked-PR watch list, and
  outlives the app. See [apps/juancoded/README.md](./apps/juancoded/README.md).
- **`apps/oracle-mcp`**: Node sidecar (Express 5 + `ws` + MCP SDK, TypeScript via `tsx`).
  MCP server + Telegram bridge + a small phone web console; talks to the native app's
  embedded server on `:4280`. Telegram is the notification/remote-steering path. It also
  owns **session recall** (`oracle_session_search` → `oracle_session_excerpt`, a local FTS5
  index over `~/.claude/projects/**/*.jsonl`) and the **SessionEnd memory-candidate hook** —
  search there first when asking "what did we decide about X"; see
  [apps/oracle-mcp/README.md](./apps/oracle-mcp/README.md).
- **`apps/design-canvas`**: the live design canvas page (Vue + OpenPencil's editor), built by
  `scripts/build-canvas.sh` on launch and served by the sidecar at `/designs/canvas/`; the app shows it in a
  `WKWebView` (`DesignCanvasHost.swift`).
- **`apps/architecture-canvas`**: the Architecture tab's page (React + LikeC4) drawing a project's
  `architecture/<topic>/model.c4`, built by the same script and served at `/architecture/canvas/`
  (`apps/oracle-mcp/src/architecture.ts`, `ArchitecturePanel.swift`). LikeC4 runs
  `likec4.config.ts`/`.js`, so the sidecar refuses folders holding one; keep it that way.
- pnpm workspaces, Node ≥ 22.24 (for the sidecar only; the native app builds with SwiftPM).

## Architecture (one paragraph)

The `juancoded` daemon owns the ptys and speaks the wire protocol
(`apps/native/Sources/JuancodeWire/WireProtocol.swift` is the Swift side of it),
broadcasting session `activity` over `/ws`. The native app relays `:4280` to it, and the
oracle sidecar keeps a single long-lived WS client to that relay
(`apps/oracle-mcp/src/native-events.ts`) and fans session events out in-process to the
Telegram bridge (`telegram.ts`), which pings the relevant chat when a session needs input
or finishes and routes replies back into the session's pty. Notifications go over Telegram —
there is no Web Push.

## Conventions

- Sidecar is all TypeScript. `verbatimModuleSyntax` is on — use `import type` for type-only imports.
- Use real newlines, not escaped ones, in any generated content.
- Prefer extracting shared logic into a module over duplicating it across files.

## Test scope

Keep tests for critical regressions: real CLI arguments and inherited environment,
session and PTY lifecycle, input delivery and routing, persistence and recovery,
wire compatibility, authorization, and operations that can lose work or leak processes.
Prefer observable behavior over implementation details. Do not add tests just for
labels, colors, formatting, UI sorting/layout, or test-report presentation.

## Before considering a task done

Run from the repo root:

- `pnpm typecheck`
- `pnpm lint`
- `pnpm test`

(`pnpm check` runs all three.) A Husky pre-commit hook runs eslint + prettier + related
vitest on staged files.

If you changed anything under `scripts/`, also run `pnpm test:scripts` (node:test over
`scripts/*.test.mjs`). It is deliberately not part of `pnpm check`: it builds real git
fixtures and spawns real processes, so it takes minutes on a loaded machine.

## Never leave a background process behind

Several tests here only fail on a loaded machine, so measuring them means generating
load. Do that with a **bounded** workload that ends by itself, typically one real
`cargo test --workspace` run you wait for. Never with a spin loop.

(A backgrounded spin loop whose `kill` never ran once span 84 orphans for 14 hours.)

- Do not use `while :` / `while true` as a load source.
- Anything you background must be torn down by a trap that fires on every exit path,
  not by a bare `kill` at the end: `trap 'kill 0' EXIT INT TERM`.
- Before you call a task done, prove you left nothing running:

```sh
ps -Ao pid,ppid,pcpu,etime,command -r | awk 'NR>1 && $2==1 && $3>3 && /zsh|bash|node|swift|cargo|vitest|python|while/'
pgrep -fl 'while :|while true'
```

Both must print nothing. A process whose PPID is 1 has outlived its parent, so nothing
will ever clean it up but you.

## Shipping: always merge and push to origin/main, no PRs

Every completed change on the `juancode` repo **MUST** be merged/rebased onto `origin/main`
and pushed to `origin/main` before finishing — do NOT open GitHub PRs unless explicitly
asked, and never leave finished changes stranded on a worktree branch (`juancode/*`) or
unpushed. `pnpm jc restart` (`scripts/juancode.sh`) automatically syncs local `main` with
`origin/main` before upgrading `juancoded` and rebuilding the app, so landing on
`origin/main` guarantees every restart applies all latest changes and nothing is missed.

From either the main checkout or any git worktree, land with:

```sh
git fetch origin && git rebase origin/main && git push origin HEAD:main
```

Then confirm `git log -1 --oneline origin/main` shows your commit. This applies to both
interactive and dispatched/background agent sessions: close beads, run the gates, commit,
rebase and push to `origin/main`, and run `bd dolt push` as part of finishing.

Orchestrated plan/implement/test chains follow `.claude/skills/run-loop/SKILL.md`.

## Run it locally

- Native app: `cd apps/native && swift run juancode-app` (embedded server on `:4280`).
- Sidecar: `pnpm dev:oracle` (or `pnpm dev` for every `apps/*` Node package).
- **Agents: do not restart the live sidecar** (on :4281) from your own shell. A copy you
  start inherits your session's environment (and sandbox, if any), outlives you as an orphan, and
  the owner cannot tell it from the real one. Tell the owner to restart it with
  `pnpm jc restart` (or by relaunching the app), which starts it detached with its log in
  `$TMPDIR/juancode-oracle-mcp.log`.
- Requires `claude`, `codex` and/or `opencode` on PATH and authenticated. Override binary
  paths with `JUANCODE_CLAUDE_BIN` / `JUANCODE_CODEX_BIN` / `JUANCODE_OPENCODE_BIN` if needed.

## Designs

A design/mockup/variants ask is a `designs/<topic>.fig` made with the oracle `design_*` tools,
never a claude.ai artifact or HTML: follow the `juancode-designs` skill
(`.claude/user-skills/juancode-designs/SKILL.md`), which also says how to land it so the
owner's Designs panel shows it without a manual pull.

## Architecture diagrams

`architecture/<topic>/model.c4` files, edited as text and checked with the oracle
`architecture_check` tool: follow the `juancode-architecture` skill
(`.claude/user-skills/juancode-architecture/SKILL.md`).

## Worktree hygiene

`pnpm loose` lists uncommitted/unpushed/PR-less/prunable worktrees. `pnpm sweep` is a dry
run (it says why it keeps each one); `--apply` removes. The daily LaunchAgent
(`apps/native/scripts/worktree-sweeper-agent.sh`) installs disarmed; read a dry run before
`arm`. Background: `docs/worktree-reclaim-2026-09-19.md`.

## Beads (`bd`)

Track work in `bd` (a SessionStart hook runs `bd prime`; rerun it after compaction).
Whenever you mention a ticket id (reports, chain notes, commit bodies), follow it with a few words
saying what it is about, e.g. `juancode-slz1 (cleanup of resurrected sessions)`; the owner cannot
decode bare ids.
