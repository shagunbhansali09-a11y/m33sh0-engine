#!/usr/bin/env bash
# Boot the meesho_avd emulator headless (idempotent) and make sure Meesho is installed.
set -euo pipefail
# shellcheck source=scripts/_common.sh
source "$(dirname "$0")/_common.sh"

ensure_kvm

if emulator_online; then
  log "$ANDROID_SERIAL is already running."
else
  if [ -n "$(emulator_pids)" ]; then
    log "Emulator process exists but is not on adb yet; waiting for it."
  else
    emulator_args
    EMU_ARGS+=(-no-window)
    if [ -n "${IN_PROXY_URL:-}" ]; then
      log "Routing emulator traffic through IN_PROXY_URL."
    elif command -v tailscale >/dev/null && tailscale status --json 2>/dev/null | grep -q '"ExitNodeStatus"'; then
      log "Routing emulator traffic through the home PC (Tailscale exit node)."
    else
      warn "IN_PROXY_URL is not set: Meesho will see the Codespace's datacenter IP."
    fi
    log "Starting $AVD_NAME headless on port $EMU_PORT..."
    adb start-server >/dev/null 2>&1 || true
    nohup emulator "${EMU_ARGS[@]}" > "$LOG_DIR/emulator.log" 2>&1 &
  fi
  wait_for_boot
fi

wait_responsive 300 || die "The emulator booted but does not respond."
tune_device
ensure_meesho_installed
log "Emulator ready: $ANDROID_SERIAL"
