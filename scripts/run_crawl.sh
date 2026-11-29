#!/usr/bin/env bash
# Headless crawl: boot emulator -> set up crawler APK -> check Meesho login ->
# trigger crawl -> guard Meesho -> pull CSV(s) to ./output/ -> upload to Sheets.
#
# Usage: ./scripts/run_crawl.sh [--mode test|full] [--timeout MINUTES] [--no-upload]
set -euo pipefail
# shellcheck source=scripts/_common.sh
source "$(dirname "$0")/_common.sh"

usage() {
  sed -n '2,5p' "$0" | sed 's/^# \{0,1\}//'
  cat <<'EOF'

Options:
  --mode test|full   Passed to the crawler start broadcast/command (default: CRAWL_MODE or "full")
  --timeout MIN      Give up after MIN minutes (default: CRAWL_TIMEOUT_MIN or 180)
  --no-upload        Pull the CSV but do not upload it to Google Sheets
  -h, --help         Show this help
Crawler settings come from crawler.env (see crawler.env.example).
EOF
}

UPLOAD=1
CRAWL_MODE="${CRAWL_MODE:-full}"
CRAWL_TIMEOUT_MIN="${CRAWL_TIMEOUT_MIN:-180}"
while [ $# -gt 0 ]; do
  case "$1" in
    --no-upload) UPLOAD=0 ;;
    --mode) [ $# -ge 2 ] || die "--mode needs a value"; CRAWL_MODE="$2"; shift ;;
    --mode=*) CRAWL_MODE="${1#*=}" ;;
    --timeout) [ $# -ge 2 ] || die "--timeout needs a value"; CRAWL_TIMEOUT_MIN="$2"; shift ;;
    --timeout=*) CRAWL_TIMEOUT_MIN="${1#*=}" ;;
    -h|--help) usage; exit 0 ;;
    *) die "Unknown option: $1 (see --help)" ;;
  esac
  shift
done
[[ "$CRAWL_TIMEOUT_MIN" =~ ^[0-9]+$ ]] || die "--timeout must be a whole number of minutes"
[[ "$CRAWL_MODE" =~ ^(test|full)$ ]] || die "--mode must be test or full"

# Optional per-crawler hooks (profile_prepare / profile_trigger / profile_stop / profile_finish).
if [ -n "${CRAWLER_PROFILE:-}" ]; then
  PROFILE_FILE="$REPO_ROOT/scripts/_profile_${CRAWLER_PROFILE}.sh"
  [ -f "$PROFILE_FILE" ] || die "CRAWLER_PROFILE=$CRAWLER_PROFILE but $PROFILE_FILE does not exist."
  # shellcheck source=scripts/_profile_meeshocrawler.sh
  source "$PROFILE_FILE"
fi
has_hook() { declare -F "$1" >/dev/null; }

POLL_SEC="${CRAWL_POLL_SEC:-15}"
IDLE_SEC="${CRAWL_IDLE_SEC:-300}"
MAX_RELAUNCH="${MAX_RELAUNCH:-5}"
LAUNCH_WAIT_SEC="${MEESHO_LAUNCH_WAIT_SEC:-15}"
LOGIN_ACTIVITY_REGEX="${LOGIN_ACTIVITY_REGEX:-[Ll]ogin|[Ss]ign[Ii]n|[Oo]tp[A-Z.]|[Oo]nboarding}"
LOGOUT_UI_REGEX="${LOGOUT_UI_REGEX:-Enter (your )?[Mm]obile [Nn]umber|Enter OTP|Verify (your )?(OTP|[Mm]obile)|Login with (phone|mobile)}"
ALLOWED_FOREGROUND_REGEX="${ALLOWED_FOREGROUND_REGEX:-^(com\.android\.systemui|com\.google\.android\.permissioncontroller|com\.android\.permissioncontroller|android)$}"
DEVICE_MARKER="/sdcard/Download/.crawl_marker"
OUT_DIR="${OUT_DIR:-$REPO_ROOT/output}"
RUN_TS="$(date +%Y%m%d_%H%M%S)"
mkdir -p "$OUT_DIR"

# ------------------------------------------------------------------ crawler APK

crawler_apks() {
  local f
  [ -d "$CRAWLER_APK_DIR" ] || return 0
  while IFS= read -r -d '' f; do printf '%s\n' "$f"; done \
    < <(find "$CRAWLER_APK_DIR" -maxdepth 1 -type f -iname '*.apk' -print0 | sort -z)
}

find_accessibility_service() {
  local pkg="$1" esc out
  esc="${pkg//./\\.}"
  out="$(ashell cmd package query-services -a android.accessibilityservice.AccessibilityService \
        | grep -oE "${esc}/[A-Za-z0-9_.\$]+" | head -1 || true)"
  if [ -z "$out" ]; then
    out="$(ashell dumpsys package "$pkg" \
          | awk '/android\.accessibilityservice\.AccessibilityService:/{f=1; next} f{print; exit}' \
          | grep -oE "${esc}/[A-Za-z0-9_.\$]+" | head -1 || true)"
  fi
  printf '%s' "$out"
}

# Both spellings of a component: pkg/.Cls and pkg/pkg.Cls
component_forms() {
  local comp="$1" pkg cls
  pkg="${comp%%/*}"; cls="${comp#*/}"
  if [[ "$cls" == .* ]]; then
    printf '%s\n%s\n' "$pkg/$cls" "$pkg/$pkg$cls"
  else
    printf '%s\n' "$pkg/$cls"
    [[ "$cls" == "$pkg".* ]] && printf '%s\n' "$pkg/${cls#"$pkg"}"
  fi
  return 0
}

accessibility_list_without() {
  local svc="$1" cur entry keep=() forms
  cur="$(ashell settings get secure enabled_accessibility_services)"
  [ "$cur" = "null" ] && cur=""
  forms="$(component_forms "$svc")"
  IFS=':' read -r -a entries <<< "$cur"
  for entry in "${entries[@]:-}"; do
    [ -n "$entry" ] || continue
    grep -qxF -- "$entry" <<< "$forms" && continue
    keep+=("$entry")
  done
  local IFS=':'
  printf '%s' "${keep[*]:-}"
}

set_accessibility() {
  local svc="$1" on="$2" list
  list="$(accessibility_list_without "$svc")"
  if [ "$on" = 1 ]; then
    list="${list:+$list:}$svc"
  fi
  if [ -n "$list" ]; then
    adbs shell settings put secure enabled_accessibility_services "$list" >/dev/null
    adbs shell settings put secure accessibility_enabled 1 >/dev/null
  else
    adbs shell settings delete secure enabled_accessibility_services >/dev/null 2>&1 || true
    adbs shell settings put secure accessibility_enabled 0 >/dev/null
  fi
}

setup_crawler() {
  local apks=() sha stamp
  mapfile -t apks < <(crawler_apks)
  if [ "${#apks[@]}" -eq 0 ] && [ -n "${CRAWLER_APK_URL:-}" ]; then
    fetch_apks "$CRAWLER_APK_URL" "$CRAWLER_APK_DIR" "crawler"
    mapfile -t apks < <(crawler_apks)
  fi

  if [ -z "${CRAWLER_PACKAGE:-}" ] && [ "${#apks[@]}" -gt 0 ]; then
    CRAWLER_PACKAGE="$(apk_package "${apks[0]}")"
  fi
  [ -n "${CRAWLER_PACKAGE:-}" ] \
    || die "No crawler APK found. Put it in apks/crawler/ (or set CRAWLER_APK_URL), or set CRAWLER_PACKAGE in crawler.env."
  [ "$CRAWLER_PACKAGE" != "$MEESHO_PKG" ] || die "apks/crawler/ contains the Meesho APK; put Meesho in ./apks/ instead."

  if [ "${#apks[@]}" -gt 0 ]; then
    sha="$(cat "${apks[@]}" | sha256sum | cut -d' ' -f1)"
    stamp="$STATE_DIR/crawler_apk.sha256"
    if pkg_installed "$CRAWLER_PACKAGE" && [ -f "$stamp" ] && [ "$(cat "$stamp")" = "$sha" ]; then
      log "Crawler $CRAWLER_PACKAGE is installed and up to date."
    else
      install_apk_set "$CRAWLER_PACKAGE" "${apks[@]}"
      printf '%s' "$sha" > "$stamp"
    fi
  else
    pkg_installed "$CRAWLER_PACKAGE" || die "Crawler $CRAWLER_PACKAGE is not installed and no APK was found."
  fi

  log "Granting crawler permissions..."
  adbs shell appops set "$CRAWLER_PACKAGE" SYSTEM_ALERT_WINDOW allow >/dev/null 2>&1 || true
  adbs shell appops set "$CRAWLER_PACKAGE" MANAGE_EXTERNAL_STORAGE allow >/dev/null 2>&1 || true
  local perm
  for perm in READ_EXTERNAL_STORAGE WRITE_EXTERNAL_STORAGE POST_NOTIFICATIONS; do
    adbs shell pm grant "$CRAWLER_PACKAGE" "android.permission.$perm" >/dev/null 2>&1 || true
  done
  adbs shell dumpsys deviceidle whitelist "+$CRAWLER_PACKAGE" >/dev/null 2>&1 || true
  adbs shell dumpsys deviceidle whitelist "+$MEESHO_PKG" >/dev/null 2>&1 || true

  if [ -z "${CRAWLER_SERVICE:-}" ]; then
    CRAWLER_SERVICE="$(find_accessibility_service "$CRAWLER_PACKAGE")"
  fi
  [ -n "$CRAWLER_SERVICE" ] \
    || die "No AccessibilityService found in $CRAWLER_PACKAGE. Set CRAWLER_SERVICE=pkg/.ServiceClass in crawler.env."
  log "Crawler service: $CRAWLER_SERVICE"
}

# ------------------------------------------------------------------ Meesho checks

logged_out_by_activity() {
  local comp="$1"
  [[ "$comp" == "$MEESHO_PKG/"* ]] || return 1
  grep -qE -- "$LOGIN_ACTIVITY_REGEX" <<< "${comp#*/}"
}

logged_out_by_ui() {
  adbs shell uiautomator dump /sdcard/window_dump.xml >/dev/null 2>&1 || return 1
  ashell cat /sdcard/window_dump.xml | grep -qE -- "$LOGOUT_UI_REGEX"
}

# Exit code 4 = logged out (retrying won't help; a new login is needed).
logout_fail() {
  printf '[%s] ERROR: %s\n' "$(date +%H:%M:%S)" "Meesho looks logged out ($1). Run ./scripts/login_meesho.sh to log in again, then re-run this script." >&2
  exit 4
}

relaunch_meesho() {
  log "Force-stopping and relaunching Meesho (app data is kept)..."
  adbs shell am force-stop "$MEESHO_PKG" >/dev/null 2>&1 || true
  sleep 2
  launch_meesho
  sleep "$LAUNCH_WAIT_SEC"
}

# ------------------------------------------------------------------ crawl trigger

trigger_crawl() {
  if has_hook profile_trigger; then
    profile_trigger
  elif [ -n "${CRAWLER_START_CMD:-}" ]; then
    local cmd="${CRAWLER_START_CMD//\{mode\}/$CRAWL_MODE}"
    log "Starting crawl: adb shell $cmd"
    # shellcheck disable=SC2086
    adbs shell $cmd || die "CRAWLER_START_CMD failed."
  elif [ -n "${CRAWLER_START_ACTION:-}" ]; then
    log "Starting crawl: broadcast $CRAWLER_START_ACTION (mode=$CRAWL_MODE)"
    # shellcheck disable=SC2086
    adbs shell am broadcast -a "$CRAWLER_START_ACTION" -p "$CRAWLER_PACKAGE" \
      --es mode "$CRAWL_MODE" ${CRAWLER_START_EXTRAS:-} || die "Start broadcast failed."
  else
    warn "No CRAWLER_START_ACTION / CRAWLER_START_CMD in crawler.env."
    warn "Relying on the AccessibilityService to start crawling on its own once Meesho is open."
  fi
}

# "mtime|size|path" for CSVs written since the crawl started.
device_csv_state() {
  local dirs="${CRAWLER_OUTPUT_DIRS:-/sdcard/Download /sdcard/Documents /sdcard/Android/data/$CRAWLER_PACKAGE/files}"
  ashell "find $dirs -type f -iname '*.csv' -newer $DEVICE_MARKER -exec stat -c '%Y|%s|%n' {} + 2>/dev/null" | sort || true
}

pull_csvs() {
  local state="$1" line path dest
  PULLED=()
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    path="${line#*|}"; path="${path#*|}"
    dest="$OUT_DIR/${RUN_TS}_$(basename "$path")"
    if adbs pull "$path" "$dest" >/dev/null 2>&1; then
      PULLED+=("$dest")
      log "Pulled $path -> output/$(basename "$dest")"
    else
      warn "Could not pull $path"
    fi
  done < <(sort -t'|' -k1,1n <<< "$state")
}

save_logcat() {
  adbs logcat -d > "$LOG_DIR/crawl_${RUN_TS}_logcat.txt" 2>/dev/null || true
}

# ------------------------------------------------------------------ main

"$REPO_ROOT/scripts/start_emulator.sh"
setup_crawler

# Pause the service while we check the login, so the crawl does not start early.
set_accessibility "$CRAWLER_SERVICE" 0
if has_hook profile_prepare; then profile_prepare; fi
relaunch_meesho
comp="$(focused_component)"
log "Foreground: ${comp:-unknown}"
if logged_out_by_activity "$comp"; then logout_fail "login activity $comp is showing"; fi
if logged_out_by_ui; then logout_fail "the login screen text is showing"; fi
log "Meesho login looks OK."

# One crawl round: trigger, then watch until the CSV settles (done), the run stalls
# (no CSV after the expected time: the crawler froze on a product), or the deadline.
crawl_round() {
  local list_count="$1" round="$2" now state last_state="" last_change stall_at win comp fg_pkg
  local relaunches=0 strikes=0 login_strikes=0 last_progress progress_line="" line
  wait_responsive 240 || die "The emulator stopped responding before the crawl started."
  adbs logcat -c >/dev/null 2>&1 || true
  adbs shell "mkdir -p /sdcard/Download && touch $DEVICE_MARKER" >/dev/null \
    || die "Could not prepare the crawl on the emulator (adb did not answer)."
  sleep 1
  log "Enabling the crawler AccessibilityService..."
  set_accessibility "$CRAWLER_SERVICE" 1
  sleep 3
  trigger_crawl
  ROUND_START=$(date +%s); last_change=$ROUND_START; last_progress=$ROUND_START
  stall_at=0
  if [ "${CRAWL_STALL_PER_PID:-0}" -gt 0 ] && [ "$list_count" -gt 0 ]; then
    stall_at=$(( ROUND_START + list_count * CRAWL_STALL_PER_PID + ${CRAWL_STALL_GRACE:-180} ))
  fi
  log "Round $round: $list_count PIDs (stall limit $([ "$stall_at" -gt 0 ] && echo "$(( stall_at - ROUND_START ))s" || echo off))."
  while :; do
    sleep "$POLL_SEC"
    now=$(date +%s)
    emulator_online || { save_logcat; die "The emulator went offline during the crawl. See $LOG_DIR/emulator.log"; }
    state="$(device_csv_state)"
    if [ "$state" != "$last_state" ]; then
      last_state="$state"; last_change=$now
      [ -n "$state" ] && log "CSV output updated ($(wc -l <<< "$state") file(s))."
    fi
    if [ -n "${CRAWLER_DONE_LOGCAT:-}" ] && adbs logcat -d 2>/dev/null | grep -qE -- "$CRAWLER_DONE_LOGCAT"; then
      ROUND_STATUS="done"; log "Crawler reported completion in logcat."; return 0
    fi
    if [ -n "$state" ] && [ $(( now - last_change )) -ge "$IDLE_SEC" ]; then
      ROUND_STATUS="done"; log "Round $round finished in $(( now - ROUND_START ))s."; return 0
    fi
    if [ "$now" -ge "$deadline" ]; then ROUND_STATUS="timeout"; return 0; fi
    # Progress signal: Android logs every Meesho page the crawler opens (one or more per PID).
    if [ -n "${CRAWL_PROGRESS_REGEX:-}" ] && [ -z "$state" ]; then
      line="$(adbs logcat -d -v time -s ActivityTaskManager:I 2>/dev/null | grep -E -- "$CRAWL_PROGRESS_REGEX" | tail -1 || true)"
      if [ -n "$line" ] && [ "$line" != "$progress_line" ]; then progress_line="$line"; last_progress=$now; fi
      if [ -n "$progress_line" ] && [ $(( now - last_progress )) -ge "${CRAWL_STALL_IDLE_SEC:-90}" ]; then
        ROUND_STATUS="stall"; warn "Round $round: no new Meesho page for $(( now - last_progress ))s; the crawler looks frozen."; return 0
      fi
    fi
    if [ "$stall_at" -gt 0 ] && [ -z "$state" ] && [ "$now" -ge "$stall_at" ]; then
      ROUND_STATUS="stall"; warn "Round $round: no result after $(( now - ROUND_START ))s; the crawler looks frozen."; return 0
    fi

    # Crash / ANR / logout guard.
    win="$(focused_window)"
    comp="$(focused_component "$win")"
    fg_pkg="${comp%%/*}"
    if grep -qE "Application (Not Responding|Error)" <<< "$win"; then
      warn "Crash/ANR dialog: $win"
      strikes=2
    elif logged_out_by_activity "$comp"; then
      login_strikes=$(( login_strikes + 1 ))
      if [ "$login_strikes" -ge 2 ]; then save_logcat; logout_fail "login activity $comp appeared during the crawl"; fi
      continue
    elif [ -n "$fg_pkg" ] && [ "$fg_pkg" != "$MEESHO_PKG" ] && [ "$fg_pkg" != "$CRAWLER_PACKAGE" ] \
         && ! grep -qE -- "$ALLOWED_FOREGROUND_REGEX" <<< "$fg_pkg"; then
      strikes=$(( strikes + 1 ))
      log "Meesho is not in the foreground ($fg_pkg), check $strikes/2."
    else
      strikes=0; login_strikes=0
    fi
    if [ "$strikes" -ge 2 ]; then
      relaunches=$(( relaunches + 1 ))
      [ "$relaunches" -le "$MAX_RELAUNCH" ] || { save_logcat; die "Meesho dropped out $MAX_RELAUNCH times; giving up. See $LOG_DIR/crawl_${RUN_TS}_logcat.txt"; }
      relaunch_meesho
      strikes=0
    fi
  done
}

deadline=$(( $(date +%s) + CRAWL_TIMEOUT_MIN * 60 ))
MAX_ROUNDS="${CRAWL_MAX_ROUNDS:-4}"
ALL_PULLED=()
SKIPPED=()
status="timeout"
round=1
list_count="${MC_PID_COUNT:-0}"
log "Crawl running (mode=$CRAWL_MODE, timeout ${CRAWL_TIMEOUT_MIN} min)."
while :; do
  crawl_round "$list_count" "$round"
  if [ "$ROUND_STATUS" != "done" ] && has_hook profile_stop; then profile_stop; fi
  state="$(device_csv_state)"
  if [ -n "$state" ]; then
    pull_csvs "$state"
    for f in "${PULLED[@]}"; do
      mv "$f" "${f%.csv}_r${round}.csv"; ALL_PULLED+=("${f%.csv}_r${round}.csv")
    done
  fi
  if [ "$ROUND_STATUS" = "done" ]; then status="done"; break; fi
  if [ "$ROUND_STATUS" = "timeout" ]; then status="timeout"; break; fi
  # Stalled: re-crawl only what's missing, skipping the product it froze on.
  if ! has_hook profile_run_list || [ "$round" -ge "$MAX_ROUNDS" ]; then status="stall"; break; fi
  run_list="$(profile_run_list)"
  remaining="$STATE_DIR/remaining.txt"
  python3 "$REPO_ROOT/scripts/crawl_merge.py" remaining "$run_list" "$remaining" "${ALL_PULLED[@]}"
  stuck="$(head -1 "$remaining")"
  if [ -n "$stuck" ]; then
    SKIPPED+=("$stuck"); warn "Skipping PID $stuck (the crawler froze on it)."
    tail -n +2 "$remaining" > "$remaining.tmp" && mv "$remaining.tmp" "$remaining"
  fi
  list_count="$(grep -c . "$remaining" || true)"
  if [ "${list_count:-0}" -eq 0 ]; then status="done"; break; fi
  round=$(( round + 1 ))
  log "Retrying the remaining $list_count PIDs (round $round of up to $MAX_ROUNDS)..."
  profile_set_run_list "$remaining"
done

if has_hook profile_finish; then profile_finish; fi
save_logcat
[ "${#ALL_PULLED[@]}" -gt 0 ] || die "No CSV was written by the crawler (status: $status). Check $LOG_DIR/crawl_${RUN_TS}_logcat.txt and ./scripts/debug_screen.sh"
if [ "${#ALL_PULLED[@]}" -gt 1 ]; then
  latest="$OUT_DIR/${RUN_TS}_combined.csv"
  python3 "$REPO_ROOT/scripts/crawl_merge.py" combine "$latest" "${ALL_PULLED[@]}"
  mkdir -p "$OUT_DIR/parts"; mv "${ALL_PULLED[@]}" "$OUT_DIR/parts/"
else
  latest="${ALL_PULLED[0]}"
fi
log "Latest CSV: output/$(basename "$latest") ($(( $(wc -l < "$latest") - 1 )) data rows)"
[ "${#SKIPPED[@]}" -eq 0 ] || warn "Skipped ${#SKIPPED[@]} PID(s) the crawler froze on: ${SKIPPED[*]}"
[ "$status" = "stall" ] && status="done" && warn "Gave up retrying after $MAX_ROUNDS rounds; uploading what was crawled."

if [ "$status" != "done" ]; then
  warn "Crawl hit the ${CRAWL_TIMEOUT_MIN}-minute timeout; the CSV may be partial. Not uploading."
  warn "Upload it manually if it looks fine: python3 scripts/upload_to_sheets.py --csv \"$latest\""
  exit 3
fi

if [ "${CRAWLER_APP_UPLOADS:-0}" = 1 ]; then
  log "The crawler app uploaded rows to the webhook itself (CRAWLER_APP_UPLOADS=1); skipping the upload script."
elif [ "$UPLOAD" = 1 ]; then
  python3 "$REPO_ROOT/scripts/upload_to_sheets.py" --csv "$latest"
else
  log "--no-upload given; skipping Google Sheets upload."
fi
log "Crawl finished."
