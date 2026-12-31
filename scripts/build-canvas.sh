#!/usr/bin/env bash
# Builds the pages the app shows in web views (apps/design-canvas, apps/architecture-canvas) into
# each one's `dist`, which the sidecar serves, when anything it is made of changed. Called by
# apps/native/scripts/dev-app.sh, not by juancode.sh: that one is already running when it pulls
# main, so its own steps are the old ones.
#
# A failed build never stops a launch: the reason goes to that page's dist-error.log, which the app
# shows, and the old page is removed because it may not speak the sidecar's protocol.
set -euo pipefail

ROOT="${JUANCODE_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

# build <page> <what to say when it fails> <other inputs...>
build() {
  local page="$1" fallback="$2" DIR LOG KEY
  shift 2
  DIR="$ROOT/apps/$page"
  LOG="$DIR/dist-error.log"

  KEY="$(cd "$ROOT" && find "apps/$page" "$@" tsconfig.base.json pnpm-lock.yaml \
    \( -name node_modules -o -name 'dist*' \) -prune -o -type f -print0 |
    LC_ALL=C sort -z | xargs -0 shasum | shasum | cut -d' ' -f1)"
  [ "$(cat "$DIR/dist/.build-key" 2>/dev/null)" = "$KEY" ] && return 0

  echo "juancode: building the $page page" >&2
  if (cd "$DIR" && pnpm build --outDir dist-new) >"$LOG" 2>&1; then
    printf '%s\n' "$KEY" >"$DIR/dist-new/.build-key"
    rm -rf "$DIR/dist"
    mv "$DIR/dist-new" "$DIR/dist"
    rm -f "$LOG"
  else
    rm -rf "$DIR/dist" "$DIR/dist-new"
    echo "juancode: warning: the $page page did not build; $fallback ($LOG)" >&2
  fi
}

build design-canvas "Designs keeps its picture view" apps/oracle-mcp/src/design-room-frame.ts
build architecture-canvas "the Architecture tab cannot show diagrams"
