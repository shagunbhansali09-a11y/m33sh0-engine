#!/usr/bin/env bash
# Save the live emulator screen and UI hierarchy to ./debug/ for inspection in VS Code.
# Note: uiautomator briefly pauses accessibility services while it dumps.
set -euo pipefail
# shellcheck source=scripts/_common.sh
source "$(dirname "$0")/_common.sh"

emulator_online || die "$ANDROID_SERIAL is not running. Start it with ./scripts/start_emulator.sh"

DEBUG_DIR="$REPO_ROOT/debug"
mkdir -p "$DEBUG_DIR"

adbs exec-out screencap -p > "$DEBUG_DIR/screen.png.tmp"
[ -s "$DEBUG_DIR/screen.png.tmp" ] || die "screencap returned nothing."
mv "$DEBUG_DIR/screen.png.tmp" "$DEBUG_DIR/screen.png"

adbs shell uiautomator dump /sdcard/window_dump.xml >/dev/null \
  || die "uiautomator dump failed (the screen may be animating; try again)."
adbs pull /sdcard/window_dump.xml "$DEBUG_DIR/window_dump.xml" >/dev/null
adbs shell rm -f /sdcard/window_dump.xml >/dev/null 2>&1 || true

log "Foreground: $(focused_component)"
log "Saved debug/screen.png and debug/window_dump.xml"
