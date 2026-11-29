#!/usr/bin/env bash
# Run the crawl on a CI machine. A failed attempt restarts the emulator and resumes (only
# what's missing is crawled again; nothing is uploaded twice). Whatever is still missing
# after that is left to the rescue machine. Only a Meesho logout fails the job.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
args=(--mode "${CRAWL_MODE:-full}")
[ "${UPLOAD:-true}" = "false" ] && args+=(--no-upload)
start=$(date +%s)
for attempt in 1 2 3; do
  ./scripts/run_crawl.sh "${args[@]}"; rc=$?
  case "$rc" in
    0) break ;;
    5) echo "Some PIDs froze the crawler; they go to the rescue machine (no point retrying here)."; break ;;
    4) echo "::error::Meesho is logged out. Log in again from a Codespace in the private repo (./scripts/login_meesho.sh)."; exit 4 ;;
    *) echo "::warning::Attempt $attempt ended with code $rc; restarting the emulator and resuming."
       timeout 150 ./scripts/stop_emulator.sh || true
       pkill -9 -f qemu-system || true; sleep 3; adb kill-server > /dev/null 2>&1 || true ;;
  esac
done
left="$(grep -c . output/missing.txt 2>/dev/null || echo 0)"
echo "Finished in $(( $(date +%s) - start ))s; ${left} PID(s) left for the rescue step."
exit 0
