#!/usr/bin/env bash
# Download the saved AVD (with the Meesho login) from the "avd-state" release and unpack it.
# Used by the daily GitHub Actions crawl.
set -euo pipefail
# shellcheck source=scripts/_common.sh
source "$(dirname "$0")/_common.sh"

RELEASE_TAG="${AVD_STATE_TAG:-avd-state}"
ASSET="meesho_avd_state.tar.zst"
AVD_ROOT="${ANDROID_AVD_HOME:-$HOME/.android/avd}"
AVD_DIR="$AVD_ROOT/$AVD_NAME.avd"
SYSIMG_PROPS="${ANDROID_HOME:-/opt/android-sdk}/system-images/android-35/google_apis/x86_64/source.properties"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
log "Downloading the saved login state..."
gh release download "$RELEASE_TAG" -p "$ASSET*" -D "$work" --clobber 2>/dev/null \
  || die "No saved login found (release '$RELEASE_TAG'). Open a Codespace and run ./scripts/login_meesho.sh once."

# Join split parts (.part00, .part01, ...) back into one file.
for base in "$ASSET" "$ASSET.enc"; do
  if compgen -G "$work/$base.part*" >/dev/null; then
    cat "$work/$base".part* > "$work/$base"
    rm -f "$work/$base".part*
  fi
done
if [ -f "$work/$ASSET.enc" ]; then
  [ -n "${AVD_STATE_KEY:-}" ] || die "The saved state is encrypted; add the AVD_STATE_KEY secret to Actions."
  openssl enc -d -aes-256-cbc -pbkdf2 -pass env:AVD_STATE_KEY -in "$work/$ASSET.enc" -out "$work/$ASSET" \
    || die "Could not decrypt the saved state (wrong AVD_STATE_KEY?)."
fi
[ -f "$work/$ASSET" ] || die "Downloaded state file is missing."

mkdir -p "$AVD_ROOT"
rm -rf "$AVD_DIR"
zstd -d -q -c "$work/$ASSET" | tar -C "$AVD_ROOT" --sparse -xf -
cat > "$AVD_ROOT/$AVD_NAME.ini" <<EOF
avd.ini.encoding=UTF-8
path=$AVD_DIR
path.rel=avd/$AVD_NAME.avd
target=android-35
EOF

# Fit the host: never ask for more emulator cores than the machine has.
cores="$(nproc)"
want=$(( cores > 4 ? 4 : cores ))
sed -i -E "s/^hw\.cpu\.ncore=.*/hw.cpu.ncore=$want/" "$AVD_DIR/config.ini"

if [ -f "$AVD_DIR/state_meta.txt" ]; then
  saved_rev="$(sed -n 's/^sysimg_revision=//p' "$AVD_DIR/state_meta.txt")"
  here_rev="$(sed -n 's/^Pkg.Revision=//p' "$SYSIMG_PROPS" 2>/dev/null || true)"
  log "Saved $(sed -n 's/^saved_at=//p' "$AVD_DIR/state_meta.txt") (system image ${saved_rev:-?}, here ${here_rev:-?})."
  if [ -n "$saved_rev" ] && [ -n "$here_rev" ] && [ "$saved_rev" != "$here_rev" ]; then
    warn "System image revision differs from the one the login was saved with; boot may be slower (it usually still works)."
  fi
fi
log "AVD restored to $AVD_DIR"
