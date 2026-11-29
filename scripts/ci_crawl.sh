#!/usr/bin/env bash
# Run the crawl on a CI machine, within a time budget. A failed attempt restarts the emulator
# and resumes (only what's missing is crawled again; nothing is uploaded twice). A machine that
# makes no progress twice in a row, or runs out of budget, stops and leaves the rest to the
# rescue machine instead of holding everyone up. Only a Meesho logout fails the job.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
mode="${CRAWL_MODE:-full}"
args=(--mode "$mode")
[ "${UPLOAD:-true}" = "false" ] && args+=(--no-upload)
count="$(grep -c . "pids/$mode.txt" 2>/dev/null || echo 0)"
# Budget: 10 min + 15 s per PID (a healthy machine needs well under half of this).
budget_min="${MACHINE_BUDGET_MIN:-$(( 10 + (count * 15 + 59) / 60 ))}"
start=$(date +%s); deadline=$(( start + budget_min * 60 ))
done_file=".state/done_${CRAWL_RUN_ID:-local}.txt"
done_count() { sort -u "$done_file" 2>/dev/null | grep -c . || true; }
echo "Budget for this machine: ${budget_min} min for ${count} PIDs."
# Report the full list before starting, so the rescue machine has it even if this machine dies early.
mkdir -p output
[ -f output/missing.txt ] || cp "pids/$mode.txt" output/missing.txt
[ -n "${CRAWL_PROGRESS_HOOK:-}" ] && "$CRAWL_PROGRESS_HOOK" output/missing.txt
rm -f .state/machine_broken
no_progress=0
for attempt in 1 2 3 4; do
  left_min=$(( (deadline - $(date +%s)) / 60 ))
  if [ "$left_min" -lt 3 ]; then echo "::warning::Time budget used up; the rest goes to the rescue machine."; touch .state/machine_broken; break; fi
  before="$(done_count)"
  CRAWL_TIMEOUT_MIN="$left_min" ./scripts/run_crawl.sh "${args[@]}"; rc=$?
  after="$(done_count)"
  case "$rc" in
    0) break ;;
    4) echo "::error::Meesho is logged out. Log in again from a Codespace in the private repo (./scripts/login_meesho.sh)."; exit 4 ;;
    5) echo "Some PIDs could not be finished here; they go to the rescue machine."; break ;;
  esac
  if [ "${after:-0}" -le "${before:-0}" ]; then no_progress=$(( no_progress + 1 )); else no_progress=0; fi
  if [ "$no_progress" -ge 2 ]; then
    echo "::warning::This machine's emulator keeps failing without progress; handing the rest to the rescue machine."; touch .state/machine_broken; break
  fi
  echo "::warning::Attempt $attempt ended with code $rc; restarting the emulator and resuming."
  timeout 120 ./scripts/stop_emulator.sh || true
  pkill -9 -f qemu-system || true; sleep 3; adb kill-server > /dev/null 2>&1 || true
done
# Make sure the latest "still to crawl" list reaches the private repo.
[ -f output/missing.txt ] && [ -n "${CRAWL_PROGRESS_HOOK:-}" ] && "$CRAWL_PROGRESS_HOOK" output/missing.txt
left="$(grep -c . output/missing.txt 2>/dev/null || true)"; left="${left:-0}"
echo "Finished in $(( $(date +%s) - start ))s; ${left} PID(s) left for the rescue step."
exit 0
