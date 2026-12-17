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
  # Newest crawler APK from the private repo (CRAWLER_APK_REF picks a branch for tests).
  [ -z "${GH_TOKEN:-}" ] || ./scripts/fetch_crawler_apk.sh || warn "Could not fetch a crawler APK; using what is installed."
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

# ------------------------------------------------------------------ batches
# The crawler gets small batches. Each batch writes its own CSV, which is uploaded at
# once, so a freeze loses at most one batch. A frozen batch is retried, then split in
# half to isolate the bad PID; two freezes in a row restart the emulator.

BATCH_SIZE="${CRAWL_BATCH_SIZE:-15}"
# PIDs are private: details that name PIDs go to logs/private.txt (part of the private
# diagnostics), never to the console, which is public on the engine repo.
plog() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*" >> "$LOG_DIR/private.txt"; }
STALL_IDLE="${CRAWL_STALL_IDLE_SEC:-120}"
DIAG_DIR="$LOG_DIR/diag"
mkdir -p "$DIAG_DIR" "$OUT_DIR"
MISSING_FILE="$OUT_DIR/missing.txt"
# PIDs crawled so far in this run. Kept across a restart of this script within the same
# run (CRAWL_RUN_ID), so a retry only crawls what is still missing and nothing is uploaded twice.
DONE_FILE="$STATE_DIR/done_${CRAWL_RUN_ID:-$RUN_TS}.txt"
touch "$DONE_FILE"
ALL_PULLED=()
FAILED=()
deadline=$(( $(date +%s) + CRAWL_TIMEOUT_MIN * 60 ))

screen_hash() { ADB_TIMEOUT=20 adbs exec-out screencap 2>/dev/null | md5sum | cut -c1-12; }

save_diag() {
  local tag="$1" d
  d="$DIAG_DIR/$(date +%H%M%S)_$tag"; mkdir -p "$d"
  ADB_TIMEOUT=20 adbs exec-out screencap -p > "$d/screen.png" 2>/dev/null || true
  focused_window > "$d/focus.txt" 2>/dev/null || true
  ADB_TIMEOUT=30 adbs shell uiautomator dump /sdcard/diag.xml >/dev/null 2>&1 \
    && ADB_TIMEOUT=30 adbs pull /sdcard/diag.xml "$d/window.xml" >/dev/null 2>&1 || true
  ADB_TIMEOUT=30 adbs logcat -d -t 3000 > "$d/logcat.txt" 2>/dev/null || true
  log "Saved diagnostics ($tag) for private review."
}

# Watch one batch until its CSV appears and settles (done), the screen freezes or the
# batch runs far over time (stall), or the overall deadline passes (timeout).
watch_batch() {
  local n="$1" t0 now state last_state="" last_change hash last_hash="" last_screen limit
  local win comp fg_pkg strikes=0 login_strikes=0 relaunches=0
  t0=$(date +%s); last_change=$t0; last_screen=$t0
  limit=$(( t0 + n * ${CRAWL_STALL_PER_PID:-12} + ${CRAWL_STALL_GRACE:-120} ))
  while :; do
    sleep "$POLL_SEC"
    now=$(date +%s)
    if ! emulator_online; then BATCH_STATUS="dead"; return 0; fi
    state="$(device_csv_state)"
    if [ "$state" != "$last_state" ]; then last_state="$state"; last_change=$now; fi
    if [ -n "$state" ] && [ $(( now - last_change )) -ge "$IDLE_SEC" ]; then BATCH_STATUS="done"; return 0; fi
    if [ "$now" -ge "$deadline" ]; then BATCH_STATUS="timeout"; return 0; fi
    if [ -z "$state" ]; then
      hash="$(screen_hash)"
      if [ -n "$hash" ] && [ "$hash" != "$last_hash" ]; then last_hash="$hash"; last_screen=$now; fi
      if [ $(( now - last_screen )) -ge "$STALL_IDLE" ]; then
        warn "Screen unchanged for $(( now - last_screen ))s: the crawler looks frozen."; BATCH_STATUS="stall"; return 0
      fi
      if [ "$now" -ge "$limit" ]; then
        warn "Batch ran $(( now - t0 ))s without finishing."; BATCH_STATUS="stall"; return 0
      fi
    fi
    # Crash / ANR / logout guard.
    win="$(focused_window)"
    comp="$(focused_component "$win")"
    fg_pkg="${comp%%/*}"
    if grep -qE "Application (Not Responding|Error)" <<< "$win"; then
      warn "Crash/ANR dialog: $win"; strikes=2
    elif logged_out_by_activity "$comp"; then
      login_strikes=$(( login_strikes + 1 ))
      if [ "$login_strikes" -ge 2 ]; then save_logcat; logout_fail "login activity $comp appeared during the crawl"; fi
      continue
    elif [ -n "$fg_pkg" ] && [ "$fg_pkg" != "$MEESHO_PKG" ] && [ "$fg_pkg" != "$CRAWLER_PACKAGE" ] \
         && ! grep -qE -- "$ALLOWED_FOREGROUND_REGEX" <<< "$fg_pkg"; then
      strikes=$(( strikes + 1 ))
    else
      strikes=0; login_strikes=0
    fi
    if [ "$strikes" -ge 2 ]; then
      relaunches=$(( relaunches + 1 ))
      if [ "$relaunches" -gt "$MAX_RELAUNCH" ]; then BATCH_STATUS="stall"; return 0; fi
      relaunch_meesho; strikes=0
    fi
  done
}

# Start the crawler on one batch file. Crawler and service are restarted fresh.
start_batch() {
  local file="$1"
  profile_set_run_list "$file"
  wait_responsive 240 || return 1
  adbs logcat -c >/dev/null 2>&1 || true
  adbs shell "mkdir -p /sdcard/Download && touch $DEVICE_MARKER" >/dev/null || return 1
  sleep 1
  set_accessibility "$CRAWLER_SERVICE" 1
  sleep 3
  trigger_crawl
}

# Pull this batch's CSV(s), record crawled PIDs, upload at once.
collect_batch() {
  local idx="$1" state f out
  state="$(device_csv_state)"
  [ -n "$state" ] || return 0
  pull_csvs "$state"
  for f in "${PULLED[@]}"; do
    out="${f%.csv}_b${idx}.csv"; mv "$f" "$out"; ALL_PULLED+=("$out")
    python3 "$REPO_ROOT/scripts/crawl_merge.py" pids "$out" >> "$DONE_FILE"
    log "Batch $idx: $(( $(wc -l < "$out") - 1 )) rows."
    if [ "$UPLOAD" = 1 ] && [ "${CRAWLER_APP_UPLOADS:-0}" != 1 ]; then
      python3 "$REPO_ROOT/scripts/upload_to_sheets.py" --csv "$out" \
        || warn "Upload of batch $idx failed; it is kept in $(basename "$out") and listed for the rescue step."
    fi
  done
}

# Write the PIDs not crawled yet (for the rescue machine) and report progress.
write_missing() {
  local src="$RUN_LIST_ALL"; [ -n "$CUT_APPLIED" ] && src="$ALLOWED_FILE"
  python3 "$REPO_ROOT/scripts/crawl_merge.py" remaining-pids "$src" "$MISSING_FILE" "$DONE_FILE" >/dev/null
  if [ -n "${CRAWL_PROGRESS_HOOK:-}" ]; then "$CRAWL_PROGRESS_HOOK" "$MISSING_FILE" || true; fi
}

restart_emulator() {
  warn "Restarting the emulator."
  stop_emulator || true
  pkill -9 -f -- "-avd ${AVD_NAME}( |\$)" 2>/dev/null || true
  sleep 3
  "$REPO_ROOT/scripts/start_emulator.sh"
  setup_crawler
}

# [MIDRUN v1] A standby machine may take the END of this list while it runs. Before each
# batch we look for a cut marker (cut-<CUT_ID>.txt, first line = first PID taken over). From
# then on this machine stops before that PID; the standby crawls the rest.
CUT_ID="${CUT_ID:-}"
ALLOWED_FILE="$STATE_DIR/allowed.txt"
CUT_APPLIED=""
check_cut() {
  [ -n "$CUT_ID" ] && [ -z "$CUT_APPLIED" ] || return 0
  local dl cut cut_pid
  dl="$(mktemp -d)"
  gh release download runs -p "cut-$CUT_ID.txt" -D "$dl" > /dev/null 2>&1 || true
  cut="$dl/cut-$CUT_ID.txt"
  if [ -s "$cut" ]; then
    cut_pid="$(awk 'NR==1{print $1}' "$cut")"
    if python3 "$REPO_ROOT/scripts/split_work.py" before "$RUN_LIST_ALL" "$cut_pid" "$ALLOWED_FILE" 2>/dev/null; then
      CUT_APPLIED=1
      log "A standby machine took the end of this list; this machine stops before it."
      plog "Standby took PIDs from $cut_pid on; this machine stops before them."
    else
      warn "Cut marker does not match this list; ignored."
    fi
  fi
  rm -rf "$dl"
}

RUN_LIST_ALL="$STATE_DIR/run_list_all.txt"
cp "$(profile_run_list)" "$RUN_LIST_ALL"
total="$(grep -c . "$RUN_LIST_ALL" || true)"
QDIR="$STATE_DIR/queue"; rm -rf "$QDIR"; mkdir -p "$QDIR"
split -l "$BATCH_SIZE" -d -a 4 "$RUN_LIST_ALL" "$QDIR/q"
mapfile -t QUEUE < <(ls "$QDIR"/q* 2>/dev/null)
log "Crawl running: $total PIDs in ${#QUEUE[@]} batches of up to $BATCH_SIZE (mode=$CRAWL_MODE)."
write_missing

idx=0; consecutive_stalls=0; status="done"
declare -A TRIES=()
while [ "${#QUEUE[@]}" -gt 0 ]; do
  if [ "$(date +%s)" -ge "$deadline" ]; then status="timeout"; warn "Time limit reached; ${#QUEUE[@]} batch(es) left for the rescue step."; break; fi
  check_cut
  file="${QUEUE[0]}"; QUEUE=("${QUEUE[@]:1}")
  # Drop PIDs already crawled (a retried batch may have partial results).
  python3 "$REPO_ROOT/scripts/crawl_merge.py" remaining-pids "$file" "$file.todo" "$DONE_FILE" >/dev/null
  if [ -n "$CUT_APPLIED" ]; then python3 "$REPO_ROOT/scripts/split_work.py" keep "$file.todo" "$ALLOWED_FILE" "$file.todo2" && mv "$file.todo2" "$file.todo"; fi
  n="$(grep -c . "$file.todo" || true)"
  [ "${n:-0}" -gt 0 ] || continue
  idx=$(( idx + 1 ))
  log "Batch $idx: $n PIDs ($(sort -u "$DONE_FILE" | grep -c . || true)/$total done)."
  if ! start_batch "$file.todo"; then BATCH_STATUS="dead"; else watch_batch "$n"; fi
  if [ "$BATCH_STATUS" = "stall" ] || [ "$BATCH_STATUS" = "dead" ]; then
    save_diag "batch${idx}_${BATCH_STATUS}"
    [ "$BATCH_STATUS" = "stall" ] && has_hook profile_stop && profile_stop
  fi
  collect_batch "$idx"
  write_missing
  case "$BATCH_STATUS" in
    done) consecutive_stalls=0 ;;
    timeout) status="timeout"; QUEUE=("$file" "${QUEUE[@]}"); break ;;
    *)
      consecutive_stalls=$(( consecutive_stalls + 1 ))
      # The crawler works in list order, so it froze on the first PID it didn't finish.
      # Set that PID aside (retried alone later) and carry on with the rest straight away.
      python3 "$REPO_ROOT/scripts/crawl_merge.py" remaining-pids "$file" "$file.left" "$DONE_FILE" >/dev/null
      suspect="$(head -1 "$file.left")"
      if [ -n "$suspect" ]; then
        tail -n +2 "$file.left" > "$file.rest"
        [ -s "$file.rest" ] && QUEUE=("$file.rest" "${QUEUE[@]}")
        TRIES[$suspect]=$(( ${TRIES[$suspect]:-0} + 1 ))
        if [ "${TRIES[$suspect]}" -ge 2 ]; then
          FAILED+=("$suspect"); warn "A PID froze the crawler twice; leaving it for the rescue step."
          plog "PID $suspect froze the crawler twice."
        else
          printf '%s\n' "$suspect" > "$QDIR/suspect_$suspect"; QUEUE+=("$QDIR/suspect_$suspect")
          log "One PID looks like the cause; it will be retried alone at the end."
          plog "PID $suspect suspected of freezing the crawler (batch $idx)."
        fi
      fi
      if [ "$BATCH_STATUS" = "dead" ] || [ "$consecutive_stalls" -ge 2 ]; then restart_emulator; consecutive_stalls=0; fi
      ;;
  esac
done

if has_hook profile_finish; then profile_finish; fi
save_logcat
write_missing
done_n="$(sort -u "$DONE_FILE" | grep -c . || true)"
missing_n="$(grep -c . "$MISSING_FILE" || true)"
if [ "${#ALL_PULLED[@]}" -gt 0 ]; then
  latest="$OUT_DIR/${RUN_TS}_combined.csv"
  python3 "$REPO_ROOT/scripts/crawl_merge.py" combine "$latest" "${ALL_PULLED[@]}"
fi
log "Result: ${done_n:-0}/$total PIDs crawled, ${missing_n:-0} missing ($status)."
[ "${#FAILED[@]}" -eq 0 ] || { warn "${#FAILED[@]} PID(s) froze the crawler twice (listed in the private log)."; plog "Froze twice: ${FAILED[*]}"; }
if [ "${missing_n:-0}" -gt 0 ]; then
  warn "${missing_n} PID(s) not crawled; they are in output/missing.txt for the rescue step."
  exit 5
fi
log "Crawl finished."
