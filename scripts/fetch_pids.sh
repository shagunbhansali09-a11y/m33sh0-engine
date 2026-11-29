#!/usr/bin/env bash
# Fetch PIDs from the PRIVATE repo and pick this machine's share.
#   fetch_pids.sh <shard> <shards>    -> share number <shard> of <shards> (round-robin)
#   fetch_pids.sh rescue <shards>     -> every PID the crawl machines did not finish
# Writes pids/full.txt and pids/test.txt and sets the step output "count". Prints counts only.
set -euo pipefail
cd "$(dirname "$0")/.."
who="$1"; shards="$2"
mode="${CRAWL_MODE:-full}"; limit="${LIMIT:-0}"; key="${RUN_KEY:?}"
mkdir -p pids .state
for f in full test; do
  gh api "repos/$GH_REPO/contents/pids/$f.txt" -H "Accept: application/vnd.github.raw" > ".state/all_$f.txt" 2>/dev/null \
    || : > ".state/all_$f.txt"
  grep -vE '^\s*(#|$)' ".state/all_$f.txt" | tr -d '\r' \
    | { if [ "$limit" -gt 0 ]; then head -n "$limit"; else cat; fi; } > ".state/list_$f.txt" || true
done

share() { awk -v n="$shards" -v i="$1" '(NR-1) % n == (i-1)' ".state/list_$2.txt"; }

if [ "$who" != "rescue" ]; then
  for f in full test; do share "$who" "$f" > "pids/$f.txt"; done
else
  dl="$(mktemp -d)"
  gh release download runs -p "missing-$key-*" -D "$dl" > /dev/null 2>&1 || true
  : > .state/rescue.txt
  for i in $(seq 1 "$shards"); do
    if [ -f "$dl/missing-$key-$i.txt" ]; then
      cat "$dl/missing-$key-$i.txt" >> .state/rescue.txt
    else
      echo "Machine $i left no progress file; its whole share goes to the rescue machine."
      share "$i" "$mode" >> .state/rescue.txt
    fi
  done
  awk 'NF && !seen[$0]++' .state/rescue.txt > "pids/$mode.txt"
  other=$([ "$mode" = full ] && echo test || echo full); : > "pids/$other.txt"
  rm -rf "$dl"
fi
count="$(grep -c . "pids/$mode.txt" || true)"
echo "${who^} machine: ${count:-0} PIDs ($mode)."
echo "count=${count:-0}" >> "${GITHUB_OUTPUT:-/dev/null}"
