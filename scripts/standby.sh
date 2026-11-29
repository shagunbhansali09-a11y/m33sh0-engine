#!/usr/bin/env bash
# Standby machine: boots its emulator at once, then waits for work. When a crawl machine
# finishes with PIDs left (it handed off after crashes, or PIDs froze), the standby claims
# that leftover list (first claim wins; GitHub refuses a second upload of the same claim
# file) and crawls it immediately — no waiting for the other machines, no cold boot.
# Progress is reported under "missing-<run>-h<shard>" so the final rescue knows what's left.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
key="${RUN_KEY:?}"; shards="${SHARDS:?}"; me="${STANDBY_ID:-1}"; mode="${CRAWL_MODE:-full}"
deadline=$(( $(date +%s) + ${STANDBY_MAX_MIN:-75} * 60 ))
poll="${STANDBY_POLL_SEC:-20}"

./scripts/fetch_pids.sh 1 "$shards" > /dev/null   # builds .state/list_<mode>.txt
share() { awk -v n="$shards" -v i="$1" '(NR-1) % n == (i-1)' ".state/list_$mode.txt"; }

echo "Standby $me: warming up the emulator..."
warm=0
if ./scripts/start_emulator.sh; then warm=1; echo "Standby $me: emulator ready, waiting for work."; else
  echo "::warning::Standby $me: emulator did not start; this standby will not take work."; fi

jobs_json() {
  GH_TOKEN="${PUBLIC_TOKEN:-}" GH_REPO="${GITHUB_REPOSITORY:-}" gh api \
    "repos/${GITHUB_REPOSITORY:-x}/actions/runs/${GITHUB_RUN_ID:-0}/attempts/${GITHUB_RUN_ATTEMPT:-1}/jobs?per_page=60" 2>/dev/null || echo '{}'
}
job_field() {  # json, shard, field(status|conclusion)
  printf '%s' "$1" | python3 -c "import json,sys
try: j=json.load(sys.stdin)
except Exception: j={}
print(next((x.get('$3') or '' for x in j.get('jobs',[]) if x.get('name')=='crawl ($2)'),''))" 2>/dev/null
}

took=0
while [ "$warm" = 1 ] && [ "$(date +%s)" -lt "$deadline" ]; do
  js="$(jobs_json)"
  dl="$(mktemp -d)"
  gh release download runs -p "*-$key-*" -D "$dl" > /dev/null 2>&1 || true
  pending=0; target=""
  for i in $(seq 1 "$shards"); do
    status="$(job_field "$js" "$i" status)"; concl="$(job_field "$js" "$i" conclusion)"
    if [ "$status" != "completed" ]; then pending=1; continue; fi
    [ -f "$dl/claim-$key-$i.txt" ] && continue
    latest="$(ls "$dl"/missing-"$key"-"$i"-*.txt 2>/dev/null | sort | tail -1 || true)"
    if [ -n "$latest" ]; then
      grep -v '^#' "$latest" | grep -q . || continue        # finished cleanly
      grep -v '^#' "$latest" > ".state/work.txt"
    elif [ "$concl" = "success" ]; then continue
    else share "$i" > ".state/work.txt"; fi
    target="$i"; break
  done
  rm -rf "$dl"
  if [ -n "$target" ]; then
    echo "standby $me" > ".state/claim-$key-$target.txt"
    if gh release upload runs ".state/claim-$key-$target.txt" > /dev/null 2>&1; then
      n="$(grep -c . .state/work.txt || true)"
      echo "Standby $me: took over machine $target's $n leftover PID(s)."
      cp .state/work.txt "pids/$mode.txt"; other=$([ "$mode" = full ] && echo test || echo full); : > "pids/$other.txt"
      rm -f output/missing.txt
      CRAWL_RUN_ID="$key-h$target" PROGRESS_KEY="missing-$key-h$target" ./scripts/ci_crawl.sh
      took=$(( took + 1 ))
      if [ -f .state/machine_broken ]; then
        echo "Standby $me: this machine's emulator is failing; stopping (the final rescue takes what's left)."; break
      fi
    fi
    continue
  fi
  if [ "$pending" = 0 ]; then echo "Standby $me: all crawl machines are done and nothing is left to take."; break; fi
  sleep "$poll"
done
echo "Standby $me took over $took machine(s)."
exit 0
