#!/usr/bin/env bash
# One entry point for running juancode day to day: the app on the Rust core, with a
# daemon that outlives the app so a relaunch never costs a session.
#
#   scripts/juancode.sh start           # sync origin/main, then app in the foreground; persistent daemon
#   scripts/juancode.sh restart         # sync origin/main, upgrade daemon in place (sessions kept), relaunch app
#   scripts/juancode.sh restart --hard  # sync origin/main, stop daemon too (asks; ENDS sessions), then start
#   scripts/juancode.sh sync            # fast-forward/rebase local main with origin/main and push local main commits
#   scripts/juancode.sh watch           # `start`, but rebuild + relaunch the app on every save
#   scripts/juancode.sh stop [--all]    # quit the app and the oracle sidecar; --all also the daemon
#   scripts/juancode.sh status          # what daemon is running and whether it matches the checkout
#   scripts/juancode.sh analytics [--days 7|30|90|all] [--json] [--clear --yes]   # usage summary
#
# Also `pnpm jc <cmd>`. The shell functions in ~/.zshrc are thin wrappers over this.
set -euo pipefail

ROOT="${JUANCODE_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
NATIVE="$ROOT/apps/native/scripts"
DAEMON="$NATIVE/juancoded.sh"

export JUANCODE_CORE=rust
export JUANCODED_PORT="${JUANCODED_PORT:-4290}"
export JUANCODE_CONFIG="${JUANCODE_CONFIG:-release}"
export JUANCODE_DAEMON_PERSIST=1

say() { printf 'juancode: %s\n' "$*" >&2; }

app_pids() { pgrep -a -f 'juancode.app/Contents/MacOS/juancode' 2>/dev/null || true; }
oracle_pids() {
  {
    pgrep -a -f 'oracle-mcp/node_modules/.*tsx.*src/index.ts' 2>/dev/null
    lsof -ti tcp:4281 -sTCP:LISTEN 2>/dev/null
  } | sort -un
}

# Waits for the pids to exit, escalating to KILL after 10s, so a relaunch never races
# the old instance for :4280.
stop_pids() {
  local what="$1" pids="$2" i
  [ -z "$pids" ] && return 0
  say "stopping $what: $(echo $pids)"
  kill $pids 2>/dev/null || true
  for i in $(seq 1 40); do
    kill -0 $pids 2>/dev/null || return 0
    sleep 0.25
  done
  say "$what did not exit on TERM, killing"
  kill -9 $pids 2>/dev/null || true
}

stop_app() { stop_pids app "$(app_pids)"; }
stop_oracle() { stop_pids "oracle sidecar" "$(oracle_pids)"; }

# pnpm records what it installed in node_modules/.pnpm/lock.yaml, so comparing against that
# (not the pre-sync lockfile) also catches a checkout that was already behind.
install_deps() {
  [ -f "$ROOT/pnpm-lock.yaml" ] || return 0
  cmp -s "$ROOT/pnpm-lock.yaml" "$ROOT/node_modules/.pnpm/lock.yaml" && return 0
  # A worktree's node_modules are symlinks into the main checkout: never install through them.
  if [ -L "$ROOT/node_modules" ]; then
    say "error: Node dependencies do not match pnpm-lock.yaml, and $ROOT/node_modules is a symlink."
    say "Run \`pnpm install --frozen-lockfile\` in the checkout it points to."
    return 1
  fi
  say "Node dependencies do not match pnpm-lock.yaml; installing"
  if ! (cd "$ROOT" && pnpm install --frozen-lockfile >&2); then
    say "error: \`pnpm install --frozen-lockfile\` failed in $ROOT (pnpm's reason is above)."
    return 1
  fi
}

# The sidecar runs `tsx` without watch, so every launch restarts it to serve current code.
start_oracle() {
  if ! install_deps && [ -n "$(oracle_pids)" ]; then
    say "the running oracle sidecar was NOT restarted; it is still on the old code."
    return 0
  fi
  stop_oracle
  (cd "$ROOT/apps/oracle-mcp" &&
    nohup pnpm start >"${TMPDIR:-/tmp}/juancode-oracle-mcp.log" 2>&1 </dev/null &)
  say "oracle sidecar started (log: ${TMPDIR:-/tmp}/juancode-oracle-mcp.log)"
}

daemon_up() { curl -fsS -m 2 -o /dev/null "http://127.0.0.1:$JUANCODED_PORT/health"; }

_SYNCED_MAIN=0

# Keep the main checkout aligned with origin/main so restarts always build and run
# the latest landed changes (including commits agents pushed from worktrees).
sync_main() {
  [ "$_SYNCED_MAIN" = "1" ] && return 0
  _SYNCED_MAIN=1
  [ "${JUANCODE_NO_PULL:-0}" = "1" ] && return 0
  local branch
  branch="$(git -C "$ROOT" rev-parse --abbrev-ref HEAD 2>/dev/null || true)"
  [ "$branch" = "main" ] || return 0
  if ! git -C "$ROOT" fetch --quiet origin main; then
    say "warning: could not fetch origin/main; continuing with local checkout"
    return 0
  fi
  local behind ahead
  behind="$(git -C "$ROOT" rev-list --count HEAD..origin/main 2>/dev/null || echo 0)"
  ahead="$(git -C "$ROOT" rev-list --count origin/main..HEAD 2>/dev/null || echo 0)"
  if [ "$behind" -gt 0 ]; then
    if [ "$ahead" -eq 0 ] && git -C "$ROOT" merge --ff-only --quiet origin/main 2>/dev/null; then
      say "fast-forwarded main by $behind commit(s) from origin/main"
    elif git -C "$ROOT" rebase --autostash --quiet origin/main; then
      say "rebased main onto origin/main ($behind behind, $ahead ahead)"
    else
      say "error: failed to sync main with origin/main ($behind behind, $ahead ahead)."
      say "Resolve git state in $ROOT (or re-run with JUANCODE_NO_PULL=1)."
      return 1
    fi
  fi
  ahead="$(git -C "$ROOT" rev-list --count origin/main..HEAD 2>/dev/null || echo 0)"
  if [ "$ahead" -gt 0 ]; then
    if git -C "$ROOT" push --quiet origin main; then
      say "pushed $ahead local main commit(s) to origin/main"
    else
      say "warning: $ahead local commit(s) on main could not be pushed to origin/main"
    fi
  fi
}

cmd_start() {
  sync_main
  start_oracle
  exec "$NATIVE/dev-app.sh" "$@"
}

cmd_watch() {
  sync_main
  # The watcher never starts a daemon, so make sure a persistent one is up first.
  daemon_up || "$DAEMON" persist >/dev/null
  start_oracle
  exec "$NATIVE/watch-app.sh" "$@"
}

cmd_restart() {
  local hard=0
  [ "${1:-}" = "--hard" ] && { hard=1; shift; }
  sync_main
  if [ "$hard" = 1 ]; then
    stop_app
    "$DAEMON" stop
  elif daemon_up; then
    if ! "$DAEMON" upgrade; then
      say "the daemon could not be upgraded in place; nothing was restarted."
      say "\`scripts/juancode.sh restart --hard\` replaces it (asks first, ends its sessions)."
      exit 1
    fi
    stop_app
  else
    stop_app
  fi
  cmd_start "$@"
}

cmd_stop() {
  stop_app
  stop_oracle
  [ "${1:-}" = "--all" ] && "$DAEMON" stop
  return 0
}

case "${1:-}" in
  start) shift; cmd_start "$@" ;;
  restart) shift; cmd_restart "$@" ;;
  sync) shift; sync_main ;;
  watch) shift; cmd_watch "$@" ;;
  stop) shift; cmd_stop "$@" ;;
  status) exec "$DAEMON" status ;;
  analytics) shift; exec node "$ROOT/scripts/analytics.mjs" "$@" ;;
  *)
    sed -n '2,14p' "$0" | sed 's/^# \{0,1\}//'
    exit 2
    ;;
esac
