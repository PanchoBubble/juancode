#!/usr/bin/env bash
# Builds the live design canvas page (apps/design-canvas) into `dist`, which the sidecar serves,
# when anything it is made of changed. Called by apps/native/scripts/dev-app.sh, not by
# juancode.sh: that one is already running when it pulls main, so its own steps are the old ones.
#
# A failed build never stops a launch: the reason goes to dist-error.log, which the Designs
# panel's switch shows, and the old page is removed because it may not speak the sidecar's protocol.
set -euo pipefail

ROOT="${JUANCODE_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
DIR="$ROOT/apps/design-canvas"
LOG="$DIR/dist-error.log"

KEY="$(cd "$ROOT" && find apps/design-canvas apps/oracle-mcp/src/design-room-frame.ts tsconfig.base.json pnpm-lock.yaml \
  \( -name node_modules -o -name 'dist*' \) -prune -o -type f -print0 |
  LC_ALL=C sort -z | xargs -0 shasum | shasum | cut -d' ' -f1)"
[ "$(cat "$DIR/dist/.build-key" 2>/dev/null)" = "$KEY" ] && exit 0

echo "juancode: building the design canvas page" >&2
if (cd "$DIR" && pnpm build --outDir dist-new) >"$LOG" 2>&1; then
  printf '%s\n' "$KEY" >"$DIR/dist-new/.build-key"
  rm -rf "$DIR/dist"
  mv "$DIR/dist-new" "$DIR/dist"
  rm -f "$LOG"
else
  rm -rf "$DIR/dist" "$DIR/dist-new"
  echo "juancode: warning: the design canvas page did not build; Designs keeps its picture view ($LOG)" >&2
fi
