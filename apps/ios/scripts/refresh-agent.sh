#!/usr/bin/env bash
# Keep the free-signed iPhone build alive. A personal-team profile expires after
# 7 days and the app then refuses to launch. Every 4 hours this checks the profile
# of the last build that reached the phone. With under 3 days left it rebuilds
# (xcodebuild -allowProvisioningUpdates renews the profile through the Apple ID
# signed in to Xcode) and reinstalls over USB or Wi-Fi. If the phone is away it
# fails, posts a notification and tries again on the next tick.
#
#   refresh-agent.sh run [--force]   check now, in this terminal
#   refresh-agent.sh install         LaunchAgent pinned to the main checkout
#   refresh-agent.sh uninstall
#   refresh-agent.sh status
#
# Env: JUANCODE_IOS_DEVICE  UDID to install to (default: the first paired physical iPhone)
set -euo pipefail

LABEL="com.juanone.juancode-ios-refresh"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
STATE="$HOME/.juancode/ios-build"
STAMP="$STATE/installed-expiry" # epoch seconds; written only after a successful install
LOG="$HOME/.juancode/logs/ios-refresh.log"
DOMAIN="gui/$(id -u)"
MIN_LEFT=$((3 * 86400))
export PATH="/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:$PATH"

# The main checkout: worktrees get swept, so the agent must not point into one.
MAIN="$(git -C "$(dirname "${BASH_SOURCE[0]}")" worktree list --porcelain | sed -n '1s/^worktree //p')"
SELF="$MAIN/apps/ios/scripts/refresh-agent.sh"

log() { printf '%s %s\n' "$(date '+%F %T')" "$*" | tee -a "$LOG" >&2; }
notify() { osascript -e "display notification \"$1\" with title \"juancode iPhone build\"" >/dev/null 2>&1 || true; }
fail() { log "FAILED: $1"; notify "$1"; exit 1; }

device() {
  [ -n "${JUANCODE_IOS_DEVICE:-}" ] && { echo "$JUANCODE_IOS_DEVICE"; return; }
  local json="$STATE/devices.json"
  xcrun devicectl list devices --json-output "$json" >/dev/null 2>&1 || return 0
  jq -r 'first(.result.devices[] | select(.hardwareProperties.platform == "iOS"
          and .hardwareProperties.reality == "physical"
          and .connectionProperties.pairingState == "paired") | .hardwareProperties.udid) // empty' "$json"
}

run() {
  mkdir -p "$STATE" "$(dirname "$LOG")"
  local now left
  now=$(date +%s)
  if [ "${1:-}" != --force ] && [ -f "$STAMP" ]; then
    left=$(($(cat "$STAMP") - now))
    if [ "$left" -gt "$MIN_LEFT" ]; then
      echo "fresh: $((left / 86400))d left" >&2
      return 0
    fi
  fi

  local udid
  udid="$(device)"
  [ -n "$udid" ] || fail "No paired iPhone found; will retry."
  log "refreshing $udid from $MAIN ($(git -C "$MAIN" rev-parse --short HEAD))"

  xcodebuild -project "$MAIN/apps/ios/Juancode.xcodeproj" -scheme Juancode -configuration Debug \
    -destination "id=$udid" -derivedDataPath "$STATE/dd" -allowProvisioningUpdates build \
    >"$STATE/build.log" 2>&1 || fail "Build failed; see $STATE/build.log"

  local app expiry
  app="$STATE/dd/Build/Products/Debug-iphoneos/Juancode.app"
  expiry="$(security cms -D -i "$app/embedded.mobileprovision" | plutil -extract ExpirationDate raw -o - -)"
  xcrun devicectl device install app --device "$udid" "$app" >"$STATE/install.log" 2>&1 \
    || fail "Install failed (is the phone nearby and unlocked?); will retry."
  date -j -u -f '%Y-%m-%dT%H:%M:%SZ' "$expiry" +%s >"$STAMP"
  log "installed; profile valid until $expiry"
}

install_agent() {
  mkdir -p "$(dirname "$PLIST")" "$(dirname "$LOG")"
  cat >"$PLIST" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key><string>$LABEL</string>
	<key>ProgramArguments</key>
	<array><string>/bin/bash</string><string>$SELF</string><string>run</string></array>
	<key>StartInterval</key><integer>14400</integer>
	<key>RunAtLoad</key><true/>
	<key>StandardOutPath</key><string>$HOME/.juancode/logs/ios-refresh.launchd.log</string>
	<key>StandardErrorPath</key><string>$HOME/.juancode/logs/ios-refresh.launchd.log</string>
</dict>
</plist>
PLIST
  plutil -lint "$PLIST" >/dev/null
  launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true
  launchctl bootstrap "$DOMAIN" "$PLIST"
  echo "installed $LABEL -> $SELF (every 4h; log $LOG)" >&2
}

case "${1:-}" in
  run) shift; run "$@" ;;
  install) install_agent ;;
  uninstall) launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true; rm -f "$PLIST"; echo "removed $LABEL" >&2 ;;
  status)
    launchctl print "$DOMAIN/$LABEL" >/dev/null 2>&1 && echo "agent: loaded" || echo "agent: not loaded"
    [ -f "$STAMP" ] && echo "installed profile expires: $(date -r "$(cat "$STAMP")")" || echo "no install recorded yet"
    tail -5 "$LOG" 2>/dev/null || true ;;
  *) sed -n '2,15p' "$0"; exit 2 ;;
esac
