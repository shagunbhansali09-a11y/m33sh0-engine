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
    # Run the emulator in a subshell that records how it ended (exit code, or the signal that
    # killed it) in emulator_exit.log. emulator.log is appended to, so a restart keeps the
    # output of the earlier run instead of overwriting it.
    echo "=== $(date -u +%FT%TZ) emulator start ===" >> "$LOG_DIR/emulator.log"
    (
      trap '' HUP
      started=$SECONDS
      set +e
      emulator "${EMU_ARGS[@]}" >> "$LOG_DIR/emulator.log" 2>&1
      rc=$?
      sig=""; [ "$rc" -gt 128 ] && sig=" (signal $((rc - 128)) $(kill -l $((rc - 128)) 2>/dev/null || true))"
      echo "$(date -u +%FT%TZ) emulator exited code=$rc$sig after $((SECONDS - started))s" >> "$LOG_DIR/emulator_exit.log"
    ) > /dev/null 2>&1 &
  fi
  wait_for_boot
fi

wait_responsive 300 || die "The emulator booted but does not respond."
tune_device
ensure_meesho_installed
log "Emulator ready: $ANDROID_SERIAL"
