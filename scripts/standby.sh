#!/usr/bin/env bash
# Standby machine: boots its emulator at once, then waits for work. Two ways to get work:
#  1. A crawl machine FINISHED with PIDs left (it handed off after crashes, or PIDs froze):
#     the standby claims that leftover list (first claim wins) and crawls it at once.
#  2. [MIDRUN v1] A crawl machine is STILL RUNNING and has a long list left: the standby takes
#     the END of that list. It uploads a cut marker (first PID of its part); the machine sees it
#     before its next batch and stops before it. The standby crawls the tail (progress key
#     missing-<run>-c<i>). The first upload wins, so only one standby can take a given cut.
# Nothing is crawled twice: the cut is placed at least two batches ahead of the running batch.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
key="${RUN_KEY:?}"; shards="${SHARDS:?}"; me="${STANDBY_ID:-1}"; mode="${CRAWL_MODE:-full}"
deadline=$(( $(date +%s) + ${STANDBY_MAX_MIN:-75} * 60 ))
poll="${STANDBY_POLL_SEC:-20}"
batch="${CUT_BATCH_SIZE:-15}"          # must match the crawl machines' batch size
margin=$(( 2 * batch )); min_tail="${CUT_MIN_PIDS:-5}"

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

# [MIDRUN v1] Take the end of machine $1's remaining list (still running). Uses the
# machine's latest progress report in $2. On success writes .state/work.txt and returns 0.
cut_tail() {
  local i="$1" dl="$2" latest cut_pid
  [ -f "$dl/cut-$key-$i.txt" ] && return 1
  latest="$(ls "$dl"/missing-"$key"-"$i"-*.txt 2>/dev/null | sort | tail -1 || true)"
  [ -n "$latest" ] || return 1
  grep -q '^# done' "$latest" && return 1
  grep -v '^#' "$latest" | awk 'NF' > ".state/remaining_$i.txt"
  cut_pid="$(python3 scripts/split_work.py tail ".state/remaining_$i.txt" "$margin" "$min_tail" 2>/dev/null)" || return 1
  [ -n "$cut_pid" ] || return 1
  printf '%s standby %s\n' "$cut_pid" "$me" > ".state/cut-$key-$i.txt"
  # First upload wins: a second standby gets a refusal and moves on.
  gh release upload runs ".state/cut-$key-$i.txt" > /dev/null 2>&1 || return 1
  python3 scripts/split_work.py from ".state/remaining_$i.txt" "$cut_pid" .state/work.txt || return 1
  echo "Standby $me: took the last $(grep -c . .state/work.txt || true) PID(s) of machine $i while it runs."
  return 0
}

took=0
while [ "$warm" = 1 ] && [ "$(date +%s)" -lt "$deadline" ]; do
  js="$(jobs_json)"
  dl="$(mktemp -d)"
  gh release download runs -p "*-$key-*" -D "$dl" > /dev/null 2>&1 || true
  pending=0; target=""; how=""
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
    target="$i"; how=claim; break
  done
  # [MIDRUN v1] Nothing finished to take: take the end of a machine that is still crawling.
  if [ -z "$target" ] && [ "$warm" = 1 ]; then
    for i in $(seq 1 "$shards"); do
      status="$(job_field "$js" "$i" status)"
      [ "$status" = "completed" ] && continue
      if cut_tail "$i" "$dl"; then target="$i"; how=cut; break; fi
    done
  fi
  rm -rf "$dl"
  if [ -n "$target" ] && [ "$how" = claim ]; then
    echo "standby $me" > ".state/claim-$key-$target.txt"
    gh release upload runs ".state/claim-$key-$target.txt" > /dev/null 2>&1 || continue
  fi
  if [ -n "$target" ]; then
    n="$(grep -c . .state/work.txt || true)"
    if [ "$how" = cut ]; then tag="c"; else tag="h"; fi
    echo "Standby $me: took over $n PID(s) from machine $target ($how)."
    cp .state/work.txt "pids/$mode.txt"; other=$([ "$mode" = full ] && echo test || echo full); : > "pids/$other.txt"
    rm -f output/missing.txt
    CRAWL_RUN_ID="$key-$tag$target" PROGRESS_KEY="missing-$key-$tag$target" ./scripts/ci_crawl.sh
    took=$(( took + 1 ))
    if [ -f .state/machine_broken ]; then
      echo "Standby $me: this machine's emulator is failing; stopping (the final rescue takes what's left)."; break
    fi
    continue
  fi
  if [ "$pending" = 0 ]; then echo "Standby $me: all crawl machines are done and nothing is left to take."; break; fi
  sleep "$poll"
done
echo "Standby $me took over $took machine(s)."
exit 0
