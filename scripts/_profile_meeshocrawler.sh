#!/usr/bin/env bash
# Hooks for the MeeshoCrawler APK (com.example.meeshocrawler), sourced by run_crawl.sh
# when CRAWLER_PROFILE=meeshocrawler.
#
# How that app works (read from the APK):
#  - PID lists live in SharedPreferences "meesho_pid_storage": saved_skus_full, saved_skus_test
#    (one PID or link per line); sheet_url = Apps Script webhook; schedule_* = daily alarms.
#  - CrawlAlarmReceiver (not exported) starts a run of the FULL list through the service.
#    It needs root to trigger from adb; the google_apis emulator image allows `adb root`.
#    It also re-arms the daily alarms, so schedule_times is cleared on the emulator.
#  - The CSV (meesho_backup_yyyyMMdd_HHmm.csv) is written to Downloads only when the run
#    ends or is stopped with "Stop & Flush Data".

MC_PREFS="shared_prefs/meesho_pid_storage.xml"
MC_RECEIVER=".CrawlAlarmReceiver"
MC_BACKUP_KEY="cs_saved_skus_full_backup"
PIDS_DIR="${PIDS_DIR:-$REPO_ROOT/pids}"
CRAWLER_STOP_TEXT="${CRAWLER_STOP_TEXT:-Stop & Flush}"
PREFS_PY=(python3 "$REPO_ROOT/scripts/crawler_prefs.py")

mc_root() {
  if [ "$(ashell id -u)" = "0" ]; then return 0; fi
  log "Switching adbd to root (needed to trigger the crawler's run receiver)..."
  adbs root >/dev/null 2>&1 || true
  sleep 2
  timeout 60 adb -s "$ANDROID_SERIAL" wait-for-device || die "Emulator did not come back after adb root."
  wait_responsive 120 || die "Emulator did not respond after adb root."
  sleep 3
  [ "$(ashell id -u)" = "0" ] || die "adb root is not available on this system image (use a google_apis image, not google_apis_playstore)."
}

mc_pull_prefs() {
  adbs exec-out run-as "$CRAWLER_PACKAGE" cat "$MC_PREFS" > "$1" 2>/dev/null || : > "$1"
  grep -q '<map' "$1" || : > "$1"
}

mc_push_prefs() {
  # The emulator can drop off adb for a moment (e.g. right after adbd restarts as root);
  # wait for it to come back and retry instead of failing the whole attempt.
  local file="$1" tmp="/data/local/tmp/mc_prefs.xml" try
  for try in 1 2 3 4 5; do
    timeout 60 adb -s "$ANDROID_SERIAL" wait-for-device >/dev/null 2>&1 || true
    if adbs push "$file" "$tmp" >/dev/null 2>&1 \
       && adbs shell chmod 644 "$tmp" >/dev/null 2>&1 \
       && adbs shell "run-as $CRAWLER_PACKAGE sh -c 'mkdir -p shared_prefs && cp $tmp $MC_PREFS && chmod 660 $MC_PREFS'" >/dev/null 2>&1; then
      adbs shell rm -f "$tmp" >/dev/null 2>&1 || true
      return 0
    fi
    warn "Could not write the crawler's settings (try $try/5); waiting for the emulator..."
    sleep $(( try * 3 ))
    wait_responsive 120 || true
  done
  die "Could not write the crawler's settings after 5 tries (is the APK a debug build?)."
}

# Called with the crawler's service disabled. Writes PID lists, turns off the app's own
# upload (unless CRAWLER_APP_UPLOADS=1) and its daily alarms.
profile_prepare() {
  local cur new args=() chosen
  mc_root
  adbs shell am force-stop "$CRAWLER_PACKAGE" >/dev/null 2>&1 || true
  cur="$STATE_DIR/mc_prefs_current.xml"; new="$STATE_DIR/mc_prefs_new.xml"
  mc_pull_prefs "$cur"

  # Heal an interrupted test run: put the real full list back.
  if "${PREFS_PY[@]}" get "$cur" "$MC_BACKUP_KEY" > "$STATE_DIR/mc_full_backup.txt"; then
    log "Restoring the full PID list saved by an earlier test run."
    args+=(--set-file "saved_skus_full=$STATE_DIR/mc_full_backup.txt" --remove "$MC_BACKUP_KEY")
  fi
  if [ -s "$PIDS_DIR/full.txt" ]; then
    args+=(--set-file "saved_skus_full=$PIDS_DIR/full.txt")
  fi
  if [ -s "$PIDS_DIR/test.txt" ]; then
    args+=(--set-file "saved_skus_test=$PIDS_DIR/test.txt")
  fi

  if [ "${CRAWLER_APP_UPLOADS:-0}" = 1 ]; then
    [ -n "${GSHEETS_WEBHOOK_URL:-}" ] || die "CRAWLER_APP_UPLOADS=1 needs the GSHEETS_WEBHOOK_URL secret."
    args+=(--set "sheet_url=$GSHEETS_WEBHOOK_URL")
  else
    args+=(--set "sheet_url=")
  fi
  args+=(--bool "schedule_enabled=false" --set "schedule_times=")
  "${PREFS_PY[@]}" apply "$cur" "$new" "${args[@]}"

  # Pick the list for this run. The receiver always runs saved_skus_full, so a test run
  # parks the full list under a backup key and puts the test list in its place.
  if [ "$CRAWL_MODE" = "test" ]; then
    chosen="$STATE_DIR/mc_test_list.txt"
    "${PREFS_PY[@]}" get "$new" saved_skus_test > "$chosen" || : > "$chosen"
    [ -s "$chosen" ] || die "The test PID list is empty. Add PIDs to pids/test.txt (one per line)."
    "${PREFS_PY[@]}" get "$new" saved_skus_full > "$STATE_DIR/mc_full_backup.txt" || : > "$STATE_DIR/mc_full_backup.txt"
    "${PREFS_PY[@]}" apply "$new" "$new" --set-file "$MC_BACKUP_KEY=$STATE_DIR/mc_full_backup.txt" \
      --set-file "saved_skus_full=$chosen"
  fi
  chosen="$STATE_DIR/mc_run_list.txt"
  "${PREFS_PY[@]}" get "$new" saved_skus_full > "$chosen" || : > "$chosen"
  [ -s "$chosen" ] || die "The full PID list is empty. Add PIDs to pids/full.txt (one per line), or enter them in the app via ./scripts/login_meesho.sh."
  MC_PID_COUNT="$(grep -c . "$chosen" || true)"
  mc_push_prefs "$new"
  log "Crawler settings written: $MC_PID_COUNT PIDs ($CRAWL_MODE), app upload $([ "${CRAWLER_APP_UPLOADS:-0}" = 1 ] && echo ON || echo OFF), daily alarms OFF."
}

profile_trigger() {
  local comp attempt
  for _ in $(seq 1 20); do
    ashell dumpsys accessibility | grep -q "${CRAWLER_SERVICE##*/}" && break
    sleep 1
  done
  for attempt in 1 2; do
    # Go Home first so "Meesho in front" really means the crawler opened it.
    adbs shell input keyevent KEYCODE_HOME >/dev/null 2>&1 || true
    sleep 2
    log "Starting crawl through ${CRAWLER_PACKAGE}/${MC_RECEIVER} (attempt $attempt)..."
    adbs shell am broadcast -n "${CRAWLER_PACKAGE}/${MC_RECEIVER}" >/dev/null || die "Broadcast to the crawler failed."
    for _ in $(seq 1 30); do
      sleep 1
      comp="$(focused_component)"
      [[ "$comp" == "$MEESHO_PKG/"* ]] && { log "Crawler opened Meesho; crawl is running ($MC_PID_COUNT PIDs)."; return 0; }
    done
    warn "Meesho did not open within 30s; the service may not be connected yet."
    sleep 5
  done
  die "The crawl did not start. Run ./scripts/debug_screen.sh and check that the crawler's AccessibilityService is ON."
}

# Timeout: press "Stop & Flush Data" so the app writes the CSV it has so far.
profile_stop() {
  local xy dump="$STATE_DIR/stop_dump.xml"
  log "Stopping the crawler with \"$CRAWLER_STOP_TEXT\" so it saves its CSV..."
  adbs shell monkey -p "$CRAWLER_PACKAGE" -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1 || true
  sleep 4
  adbs shell uiautomator dump /sdcard/stop_dump.xml >/dev/null 2>&1 || true
  adbs pull /sdcard/stop_dump.xml "$dump" >/dev/null 2>&1 || true
  if xy="$("${PREFS_PY[@]}" tap-target "$dump" "$CRAWLER_STOP_TEXT" 2>/dev/null)"; then
    # shellcheck disable=SC2086
    adbs shell input tap $xy
    sleep 20
  else
    warn "Could not find the \"$CRAWLER_STOP_TEXT\" button; the CSV may be missing."
  fi
}

# Put the real full list back after a test run.
profile_finish() {
  [ "$CRAWL_MODE" = "test" ] || return 0
  local cur="$STATE_DIR/mc_prefs_current.xml" new="$STATE_DIR/mc_prefs_new.xml"
  set_accessibility "$CRAWLER_SERVICE" 0
  adbs shell am force-stop "$CRAWLER_PACKAGE" >/dev/null 2>&1 || true
  mc_pull_prefs "$cur"
  if "${PREFS_PY[@]}" get "$cur" "$MC_BACKUP_KEY" > "$STATE_DIR/mc_full_backup.txt"; then
    "${PREFS_PY[@]}" apply "$cur" "$new" --set-file "saved_skus_full=$STATE_DIR/mc_full_backup.txt" --remove "$MC_BACKUP_KEY"
    mc_push_prefs "$new"
    log "Full PID list restored after the test run."
  fi
}

# Path of the PID list the current run uses (written by profile_prepare).
profile_run_list() { printf '%s' "$STATE_DIR/mc_run_list.txt"; }

# Replace the list the crawler runs (for a retry round). Crawler must not be running.
profile_set_run_list() {
  local list="$1" cur="$STATE_DIR/mc_prefs_current.xml" new="$STATE_DIR/mc_prefs_new.xml"
  set_accessibility "$CRAWLER_SERVICE" 0
  adbs shell am force-stop "$CRAWLER_PACKAGE" >/dev/null 2>&1 || true
  mc_pull_prefs "$cur"
  "${PREFS_PY[@]}" apply "$cur" "$new" --set-file "saved_skus_full=$list"
  mc_push_prefs "$new"
  MC_PID_COUNT="$(grep -c . "$list" || true)"
  cp "$list" "$STATE_DIR/mc_run_list.txt"
  relaunch_meesho
}
