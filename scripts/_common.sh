#!/usr/bin/env bash
# Shared helpers, sourced by the other scripts. Not meant to be run directly.
# shellcheck disable=SC2034

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# crawler.env holds non-secret crawler settings. Values already set in the
# environment (e.g. Codespaces Secrets) win over the file.
load_env_file() {
  local file="$1" key val
  [ -f "$file" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%$'\r'}"
    [[ "$line" =~ ^[[:space:]]*(#|$) ]] && continue
    key="${line%%=*}"; val="${line#*=}"
    key="${key//[[:space:]]/}"
    [[ "$key" =~ ^[A-Z_][A-Z0-9_]*$ ]] || continue
    [ -n "${!key+x}" ] && continue
    val="${val#"${val%%[![:space:]]*}"}"; val="${val%"${val##*[![:space:]]}"}"
    if [[ "$val" =~ ^\"(.*)\"$ || "$val" =~ ^\'(.*)\'$ ]]; then val="${BASH_REMATCH[1]}"; fi
    export "$key=$val"
  done < "$file"
}
load_env_file "$REPO_ROOT/crawler.env"

export ANDROID_SERIAL="${ANDROID_SERIAL:-emulator-5554}"
AVD_NAME="${AVD_NAME:-meesho_avd}"
EMU_PORT="${ANDROID_SERIAL#emulator-}"
MEESHO_PKG="com.meesho.supply"
APK_DIR="$REPO_ROOT/apks"
CRAWLER_APK_DIR="$APK_DIR/crawler"
# Overridable so several emulators can run side by side without sharing files.
LOG_DIR="${LOG_DIR:-$REPO_ROOT/logs}"
STATE_DIR="${STATE_DIR:-$REPO_ROOT/.state}"
BOOT_TIMEOUT_SEC="${BOOT_TIMEOUT_SEC:-600}"
mkdir -p "$LOG_DIR" "$STATE_DIR"

log()  { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*"; }
warn() { printf '[%s] WARNING: %s\n' "$(date +%H:%M:%S)" "$*" >&2; }
die()  { printf '[%s] ERROR: %s\n' "$(date +%H:%M:%S)" "$*" >&2; exit 1; }

# Every adb call has a time limit, so a frozen emulator can't hang the run forever.
# Long operations (installs, big pulls) call it with ADB_TIMEOUT set higher.
adbs() { timeout "${ADB_TIMEOUT:-90}" adb -s "$ANDROID_SERIAL" "$@"; }
# adb shell output without carriage returns. Output is read in full before printing, so a
# reader that stops early (grep -q / -m1) can't cause "Broken pipe" errors or a false result.
ashell() {
  local out
  out="$(adbs shell "$@" 2>/dev/null)" || true
  out="${out//$'\r'/}"
  [ -n "$out" ] && printf '%s\n' "$out" 2>/dev/null
  return 0
}

ensure_kvm() {
  if [ ! -e /dev/kvm ]; then
    die "/dev/kvm not found. The emulator needs KVM: create a 4-core (or larger) Codespace and make sure .devcontainer/devcontainer.json still has \"runArgs\": [\"--device=/dev/kvm\"]."
  fi
  if [ ! -w /dev/kvm ]; then
    sudo chmod 666 /dev/kvm || die "Could not make /dev/kvm writable (sudo chmod 666 /dev/kvm failed)."
  fi
}

emulator_online() {
  adb devices 2>/dev/null | awk -v s="$ANDROID_SERIAL" '$1==s && $2=="device"{f=1} END{exit !f}'
}

emulator_pids() {
  pgrep -f -- "-avd ${AVD_NAME}( |\$)" 2>/dev/null || true
}

# Common emulator flags. Never -wipe-data: the AVD userdata disk holds the Meesho login.
emulator_args() {
  # Host-side SwiftShader segfaults (exit 139) intermittently on some runners. EMU_GPU forces a
  # mode; otherwise, once a segfault is recorded in emulator_exit.log, fall back to guest
  # (in-guest software) rendering, which never touches the host GL stack.
  local gpu="${EMU_GPU:-swiftshader_indirect}"
  if [ -z "${EMU_GPU:-}" ] && grep -q 'code=139' "$LOG_DIR/emulator_exit.log" 2>/dev/null; then
    gpu=guest
    warn "Earlier emulator segfault recorded; using -gpu guest."
  fi
  EMU_ARGS=(-avd "$AVD_NAME" -port "$EMU_PORT"
            -gpu "$gpu" -noaudio -no-boot-anim
            -camera-back none -no-snapshot-save
            -timezone "${EMU_TIMEZONE:-Asia/Kolkata}")
  if [ -n "${IN_PROXY_URL:-}" ]; then
    EMU_ARGS+=(-http-proxy "$IN_PROXY_URL")
  fi
}

wait_for_boot() {
  local deadline=$(( $(date +%s) + BOOT_TIMEOUT_SEC ))
  log "Waiting for $ANDROID_SERIAL to boot (up to ${BOOT_TIMEOUT_SEC}s)..."
  timeout "$BOOT_TIMEOUT_SEC" adb -s "$ANDROID_SERIAL" wait-for-device \
    || die "Emulator did not appear on adb. See $LOG_DIR/emulator.log"
  until [ "$(ashell getprop sys.boot_completed)" = "1" ]; do
    [ "$(date +%s)" -lt "$deadline" ] || die "Emulator boot timed out. See $LOG_DIR/emulator.log"
    [ -n "$(emulator_pids)" ] || die "Emulator process exited during boot. See $LOG_DIR/emulator.log"
    sleep 3
  done
  log "Boot completed."
}

# Wait until the emulator answers quickly again (it can be swamped for a minute or two
# right after boot or after Meesho starts).
wait_responsive() {
  local limit="${1:-240}" t0 waited
  [ "$limit" -le "${WAIT_RESPONSIVE_MAX:-100000}" ] || limit="$WAIT_RESPONSIVE_MAX"
  t0=$(date +%s)
  until [ "$(ADB_TIMEOUT=15 ashell echo ok)" = "ok" ]; do
    [ -n "$(emulator_pids)" ] || { warn "The emulator process has exited."; return 1; }
    waited=$(( $(date +%s) - t0 ))
    [ "$waited" -lt "$limit" ] || return 1
    [ "$waited" -ge 15 ] && [ $(( waited % 30 )) -lt 3 ] && log "Emulator is busy; waiting (${waited}s)..."
    sleep 3
  done
  return 0
}

tune_device() {
  adbs shell settings put global window_animation_scale 0 >/dev/null 2>&1 || true
  adbs shell settings put global transition_animation_scale 0 >/dev/null 2>&1 || true
  adbs shell settings put global animator_duration_scale 0 >/dev/null 2>&1 || true
  adbs shell settings put system screen_off_timeout 2147483647 >/dev/null 2>&1 || true
  adbs shell svc power stayon true >/dev/null 2>&1 || true
  adbs shell input keyevent KEYCODE_WAKEUP >/dev/null 2>&1 || true
  adbs shell wm dismiss-keyguard >/dev/null 2>&1 || true
  # Optional smaller screen: less for the software GPU to draw. The crawler reads text, not pixels.
  if [ -n "${EMU_SCREEN:-}" ]; then
    adbs shell wm size "$EMU_SCREEN" >/dev/null 2>&1 || warn "Could not set screen size $EMU_SCREEN"
  fi
  if [ -n "${EMU_DENSITY:-}" ]; then
    adbs shell wm density "$EMU_DENSITY" >/dev/null 2>&1 || warn "Could not set density $EMU_DENSITY"
  fi
  # Mumbai (longitude latitude).
  adbs emu geo fix 72.8777 19.0760 >/dev/null 2>&1 || warn "Could not set GPS location"
}

# Clean shutdown so Android flushes app data (the Meesho session) to the AVD disk.
stop_emulator() {
  local pids i
  pids="$(emulator_pids)"
  if [ -z "$pids" ] && ! emulator_online; then
    return 0
  fi
  log "Shutting down emulator cleanly..."
  if emulator_online; then
    adbs shell sync >/dev/null 2>&1 || true
    adbs emu kill >/dev/null 2>&1 || true
  fi
  for i in $(seq 1 120); do
    [ -z "$(emulator_pids)" ] && break
    sleep 1
  done
  pids="$(emulator_pids)"
  if [ -n "$pids" ]; then
    warn "Emulator still running after 120s; sending SIGTERM."
    # shellcheck disable=SC2086
    kill -TERM $pids 2>/dev/null || true
    sleep 10
  fi
  rm -f "${ANDROID_AVD_HOME:-$HOME/.android/avd}/$AVD_NAME.avd/"*.lock 2>/dev/null || true
  log "Emulator stopped."
}

pkg_installed() {
  ashell pm path "$1" | grep -q '^package:'
}

# Package name of an APK file (empty if it cannot be read).
apk_package() {
  local apk="$1" out=""
  if command -v aapt2 >/dev/null 2>&1; then
    out="$(aapt2 dump packagename "$apk" 2>/dev/null | head -1 || true)"
  fi
  if [ -z "$out" ] && command -v aapt >/dev/null 2>&1; then
    out="$(aapt dump badging "$apk" 2>/dev/null | sed -n "s/^package: name='\([^']*\)'.*/\1/p" | head -1 || true)"
  fi
  printf '%s' "$out"
}

# Download an APK or a bundle of split APKs (.zip/.xapk/.apks) into a folder.
fetch_apks() {
  local url="$1" dest="$2" name="$3" tmp
  mkdir -p "$dest"
  tmp="$(mktemp "$STATE_DIR/download.XXXXXX")"
  log "Downloading $name from the configured URL..."
  curl -fL --retry 3 --retry-delay 5 --connect-timeout 30 -o "$tmp" "$url" \
    || { rm -f "$tmp"; die "Download of $name failed."; }
  if unzip -Z1 "$tmp" 2>/dev/null | grep -qiE '\.apk$'; then
    log "Bundle of split APKs detected; extracting."
    unzip -o -j -q "$tmp" '*.apk' -d "$dest" || { rm -f "$tmp"; die "Could not extract APKs from the $name bundle."; }
    rm -f "$tmp"
  elif unzip -Z1 "$tmp" 2>/dev/null | grep -qx 'AndroidManifest.xml'; then
    mv "$tmp" "$dest/$name.apk"
  else
    rm -f "$tmp"
    die "The $name download is neither an APK nor a zip of APKs (encrypted .apkm files are not supported)."
  fi
}

# Unpack APK bundles (.apkm from APKMirror, .xapk, .apks, .zip) dropped into a folder.
expand_bundles() {
  local dir="$1" b stamp
  [ -d "$dir" ] || return 0
  while IFS= read -r -d '' b; do
    stamp="$STATE_DIR/bundle_$(basename "$b").done"
    [ -f "$stamp" ] && [ "$stamp" -nt "$b" ] && continue
    if unzip -Z1 "$b" 2>/dev/null | grep -qiE '\.apk$'; then
      log "Unpacking $(basename "$b")..."
      unzip -o -j -q "$b" '*.apk' -d "$dir" || die "Could not unpack $(basename "$b") (encrypted .apkm files are not supported)."
      touch "$stamp"
    else
      warn "$(basename "$b") has no APKs inside; skipping."
    fi
  done < <(find "$dir" -maxdepth 1 -type f \( -iname '*.apkm' -o -iname '*.xapk' -o -iname '*.apks' -o -iname '*.zip' \) -print0)
}

# Drop CPU splits for other ABIs (bundles ship arm, arm64, x86 and x86_64 splits).
filter_abi_splits() {
  local abi f name have=0 out=()
  abi="$(ashell getprop ro.product.cpu.abi)"; abi="${abi//-/_}"
  for f in "$@"; do [[ "$(basename "$f")" == "split_config.${abi}.apk" ]] && have=1; done
  for f in "$@"; do
    name="$(basename "$f")"
    if [ "$have" = 1 ] && [[ "$name" =~ ^split_config\.(armeabi_v7a|arm64_v8a|x86|x86_64)\.apk$ ]] \
       && [ "$name" != "split_config.${abi}.apk" ]; then
      continue
    fi
    out+=("$f")
  done
  printf '%s\n' "${out[@]}"
}

# Install all APKs in a list (single or split) for one package. Keeps app data.
install_apk_set() {
  local pkg="$1"; shift
  local apks=()
  mapfile -t apks < <(filter_abi_splits "$@")
  [ "${#apks[@]}" -gt 0 ] || die "No APK files to install for $pkg."
  if [ "${#apks[@]}" -eq 1 ]; then
    log "Installing $pkg (single APK)..."
    if ! ADB_TIMEOUT=900 adbs install -r -g "${apks[0]}"; then
      # A different signing key than the installed copy: remove it and install fresh.
      warn "Install over the existing $pkg failed; uninstalling it and installing again."
      adbs uninstall "$pkg" >/dev/null 2>&1 || true
      ADB_TIMEOUT=900 adbs install -r -g "${apks[0]}" || die "adb install failed for $pkg."
    fi
  else
    log "Installing $pkg (${#apks[@]} split APKs)..."
    ADB_TIMEOUT=900 adbs install-multiple -r -g "${apks[@]}" || die "adb install-multiple failed for $pkg."
  fi
  pkg_installed "$pkg" || die "$pkg still not installed after adb install."
}

# APK files in a folder (top level only) that belong to the given package.
# If the package cannot be read from a file (no aapt), the file is kept.
apks_for_package() {
  local dir="$1" pkg="$2" f p
  [ -d "$dir" ] || return 0
  while IFS= read -r -d '' f; do
    p="$(apk_package "$f")"
    if [ -z "$p" ] || [ "$p" = "$pkg" ]; then
      printf '%s\n' "$f"
    fi
  done < <(find "$dir" -maxdepth 1 -type f -iname '*.apk' -print0 | sort -z)
}

ensure_meesho_installed() {
  if pkg_installed "$MEESHO_PKG"; then
    log "Meesho ($MEESHO_PKG) is installed."
    return 0
  fi
  local apks=()
  expand_bundles "$APK_DIR"
  mapfile -t apks < <(apks_for_package "$APK_DIR" "$MEESHO_PKG")
  if [ "${#apks[@]}" -eq 0 ]; then
    [ -n "${MEESHO_APK_URL:-}" ] \
      || die "Meesho is not installed and ./apks/ has no Meesho .apk. Put the APK (or split APKs) in ./apks/ or set the MEESHO_APK_URL secret."
    fetch_apks "$MEESHO_APK_URL" "$APK_DIR" "meesho"
    mapfile -t apks < <(apks_for_package "$APK_DIR" "$MEESHO_PKG")
    [ "${#apks[@]}" -gt 0 ] || die "The downloaded file does not contain a $MEESHO_PKG APK."
  fi
  install_apk_set "$MEESHO_PKG" "${apks[@]}"
}

# "pkg/activity" (or the window title) of what has focus right now.
focused_window() {
  local line
  line="$(ashell dumpsys window | grep -m1 -E 'mCurrentFocus=' || true)"
  if [ -z "$line" ] || [[ "$line" == *"=null"* ]]; then
    line="$(ashell dumpsys window | grep -m1 -E 'mFocusedApp=' || true)"
  fi
  printf '%s' "$line"
}

# Extract "pkg/activity" from a focus line (default: the current one).
focused_component() {
  local line="${1-$(focused_window)}"
  grep -oE '[A-Za-z0-9_]+(\.[A-Za-z0-9_]+)+/[A-Za-z0-9_.$]+' <<< "$line" | head -1 || true
}

launch_meesho() {
  adbs shell monkey -p "$MEESHO_PKG" -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1 \
    || warn "Could not launch $MEESHO_PKG"
  wait_responsive 240 || die "The emulator stopped responding after starting Meesho."
}
