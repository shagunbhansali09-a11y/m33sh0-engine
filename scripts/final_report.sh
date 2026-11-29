#!/usr/bin/env bash
# Summarise the run (counts only) and remove this run's temporary progress files.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
key="${RUN_KEY:?}"
dl="$(mktemp -d)"
gh release download runs -p "missing-$key-*" -D "$dl" > /dev/null 2>&1 || true
latest="$(ls "$dl"/missing-"$key"-rescue2-*.txt 2>/dev/null | sort | tail -1 || true)"
[ -n "$latest" ] || latest="$(ls "$dl"/missing-"$key"-rescue-*.txt 2>/dev/null | sort | tail -1 || true)"
if [ -n "$latest" ]; then
  left="$(grep -vc '^#' "$latest" || true)"
elif [ -s pids/"${CRAWL_MODE:-full}".txt ]; then
  left="$(grep -c . pids/"${CRAWL_MODE:-full}".txt || true)"   # rescue had work but never reported
else
  left=0
fi
gh release download runs -p "claim-$key-*" -D "$dl" > /dev/null 2>&1 || true
for f in "$dl"/missing-"$key"-* "$dl"/claim-"$key"-*; do
  [ -f "$f" ] && gh release delete-asset runs "$(basename "$f")" -y > /dev/null 2>&1
done
rm -rf "$dl"
if [ "${left:-0}" -gt 0 ]; then
  echo "::warning::${left} PID(s) could not be crawled even by the rescue machine (details in the private diagnostics)."
else
  echo "All PIDs crawled and uploaded."
fi
exit 0
