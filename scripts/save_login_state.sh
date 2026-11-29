#!/usr/bin/env bash
# Pack the AVD (which holds the Meesho login) and upload it as a private release asset
# ("avd-state") so the daily GitHub Actions crawl can reuse the login.
# Runs automatically at the end of ./scripts/login_meesho.sh and after each successful
# daily crawl. Set AVD_STATE_KEY to encrypt the file (same secret in Codespaces and Actions).
set -euo pipefail
# shellcheck source=scripts/_common.sh
source "$(dirname "$0")/_common.sh"

RELEASE_TAG="${AVD_STATE_TAG:-avd-state}"
ASSET="meesho_avd_state.tar.zst"
AVD_ROOT="${ANDROID_AVD_HOME:-$HOME/.android/avd}"
AVD_DIR="$AVD_ROOT/$AVD_NAME.avd"
QEMU_IMG="${ANDROID_HOME:-/opt/android-sdk}/emulator/qemu-img"
SYSIMG_PROPS="${ANDROID_HOME:-/opt/android-sdk}/system-images/android-35/google_apis/x86_64/source.properties"

[ -d "$AVD_DIR" ] || die "AVD not found at $AVD_DIR"
[ -z "$(emulator_pids)" ] || die "The emulator is still running. Stop it first (./scripts/stop_emulator.sh)."
for bin in zstd gh python3; do command -v "$bin" >/dev/null 2>&1 || die "$bin is not installed."; done
gh auth status >/dev/null 2>&1 || [ -n "${GH_TOKEN:-${GITHUB_TOKEN:-}}" ] || die "gh is not logged in (run: gh auth login)."

# Fold qcow2 overlays that sit on top of the AVD's own disks into those disks, and drop
# overlays of the read-only system image (the emulator recreates them on boot).
shopt -s nullglob
for q in "$AVD_DIR"/*.qcow2; do
  backing=""
  if [ -x "$QEMU_IMG" ]; then
    backing="$("$QEMU_IMG" info --output=json "$q" 2>/dev/null \
      | python3 -c 'import json,sys; print(json.load(sys.stdin).get("backing-filename",""))' || true)"
  fi
  if [ -n "$backing" ] && [ -f "$AVD_DIR/$(basename "$backing")" ]; then
    log "Merging $(basename "$q") into $(basename "$backing")..."
    "$QEMU_IMG" commit -q "$q" || die "qemu-img commit failed for $q"
  elif [ -z "$backing" ] && [ ! -x "$QEMU_IMG" ]; then
    die "qemu-img not found at $QEMU_IMG; cannot merge $(basename "$q") safely."
  fi
  rm -f "$q"
done
shopt -u nullglob

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
{
  echo "saved_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "saved_from=${CODESPACE_NAME:+codespace}${GITHUB_ACTIONS:+actions}"
  [ -f "$SYSIMG_PROPS" ] && grep -E '^Pkg.Revision=' "$SYSIMG_PROPS" | sed 's/^Pkg.Revision=/sysimg_revision=/'
} > "$AVD_DIR/state_meta.txt"

log "Packing $AVD_NAME (sparse disk, zstd)..."
tar -C "$AVD_ROOT" --sparse \
    --exclude='*.lock' --exclude='snapshots' --exclude='*.qcow2' --exclude='hardware-qemu.ini' \
    --exclude='emu-launch-params.txt' --exclude='tmpAdbCmds' \
    -cf - "$AVD_NAME.avd" | zstd -T0 -9 -q -o "$work/$ASSET"
file_to_upload="$work/$ASSET"
if [ -n "${AVD_STATE_KEY:-}" ]; then
  openssl enc -aes-256-cbc -pbkdf2 -salt -pass env:AVD_STATE_KEY -in "$work/$ASSET" -out "$work/$ASSET.enc"
  rm -f "$work/$ASSET"
  file_to_upload="$work/$ASSET.enc"
fi
log "State file: $(du -h "$file_to_upload" | cut -f1)"

# GitHub release assets are capped at 2 GiB each: split bigger files into 1900 MB parts.
parts=("$file_to_upload")
if [ "$(stat -c %s "$file_to_upload")" -gt $(( ${STATE_PART_MB:-1900} * 1024 * 1024 )) ]; then
  split -b "${STATE_PART_MB:-1900}M" -d -a 2 "$file_to_upload" "$file_to_upload.part"
  rm -f "$file_to_upload"
  parts=("$file_to_upload".part*)
  log "Split into ${#parts[@]} parts."
fi

if ! gh release view "$RELEASE_TAG" >/dev/null 2>&1; then
  gh release create "$RELEASE_TAG" --title "Emulator login state (do not delete)" --prerelease \
    --notes "Saved emulator disk with the Meesho login, used by the daily crawl workflow." >/dev/null
fi
# Replace every earlier state file (whole, encrypted or split) with the new one.
while IFS= read -r old; do
  [ -n "$old" ] && gh release delete-asset "$RELEASE_TAG" "$old" -y >/dev/null 2>&1 || true
done < <(gh release view "$RELEASE_TAG" --json assets --jq '.assets[].name' 2>/dev/null | grep "^$ASSET" || true)
gh release upload "$RELEASE_TAG" "${parts[@]}" --clobber >/dev/null
log "Login state uploaded to release '$RELEASE_TAG'. The daily crawl will use it."
