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

shards_leftovers() {  # everything the crawl machines left -> .state/rescue.txt
  # [MIDRUN v1] A machine can have three kinds of files: its own latest list (what it kept),
  # a claim takeover (h<i>: a standby took the whole leftover), and a mid-run cut (c<i>: a
  # standby took the end of the list). Each PID is counted once; the awk at the end dedupes.
  local dl="$1" i latest own hand cutp concl jobs_json cutpid
  jobs_json="$(GH_TOKEN="${PUBLIC_TOKEN:-}" GH_REPO="${GITHUB_REPOSITORY:-}" gh api \
    "repos/${GITHUB_REPOSITORY:-x}/actions/runs/${GITHUB_RUN_ID:-0}/attempts/${GITHUB_RUN_ATTEMPT:-1}/jobs?per_page=50" 2>/dev/null || echo '{}')"
  : > .state/rescue.txt
  for i in $(seq 1 "$shards"); do
    own="$(ls "$dl"/missing-"$key"-"$i"-*.txt 2>/dev/null | sort | tail -1 || true)"
    hand="$(ls "$dl"/missing-"$key"-h"$i"-*.txt 2>/dev/null | sort | tail -1 || true)"
    cutp="$(ls "$dl"/missing-"$key"-c"$i"-*.txt 2>/dev/null | sort | tail -1 || true)"
    concl="$(printf '%s' "$jobs_json" | python3 -c "import json,sys
try: j=json.load(sys.stdin)
except Exception: j={}
print(next((x.get('conclusion') or '' for x in j.get('jobs',[]) if x.get('name')=='crawl ($i)'),''))" 2>/dev/null || true)"
    # Own list: skip it when a standby took the whole leftover and reported (h<i> covers it).
    if [ -n "$own" ] && { [ ! -f "$dl/claim-$key-$i.txt" ] || [ -z "$hand" ]; }; then
      grep -v '^#' "$own" >> .state/rescue.txt || true
    fi
    [ -n "$hand" ] && { grep -v '^#' "$hand" >> .state/rescue.txt || true; }
    if [ -n "$cutp" ]; then
      grep -v '^#' "$cutp" >> .state/rescue.txt || true
    elif [ -f "$dl/cut-$key-$i.txt" ]; then
      # A standby took the end but never reported (it died early): its part is the tail from the cut.
      cutpid="$(awk 'NR==1{print $1}' "$dl/cut-$key-$i.txt")"
      share "$i" "$mode" | awk -v c="$cutpid" 'f||$0==c{f=1} f' >> .state/rescue.txt || true
      echo "Machine $i: a standby took the end of its list and left no report; that tail goes to the rescue machine."
    fi
    if [ -z "$own" ] && [ -z "$hand" ] && [ -z "$cutp" ] && [ ! -f "$dl/cut-$key-$i.txt" ]; then
      if [ "$concl" = "success" ]; then
        echo "::warning::Machine $i finished but left no progress file; not re-crawling its share (avoids duplicates)."
      else
        echo "Machine $i (${concl:-unknown}) left no progress file; its whole share goes to the rescue machine."
        share "$i" "$mode" >> .state/rescue.txt
      fi
    fi
  done
}

if [ "$who" != "rescue" ] && [ "$who" != "rescue2" ]; then
  for f in full test; do share "$who" "$f" > "pids/$f.txt"; done
else
  dl="$(mktemp -d)"
  gh release download runs -p "missing-$key-*" -D "$dl" > /dev/null 2>&1 || true
  gh release download runs -p "cut-$key-*" -D "$dl" > /dev/null 2>&1 || true
  gh release download runs -p "claim-$key-*" -D "$dl" > /dev/null 2>&1 || true
  first="$(ls "$dl"/missing-"$key"-rescue-*.txt 2>/dev/null | sort | tail -1 || true)"
  if [ "$who" = "rescue2" ] && [ -n "$first" ]; then
    grep -v '^#' "$first" > .state/rescue.txt || true
  else
    shards_leftovers "$dl"
  fi
  awk 'NF && !/^#/ && !seen[$0]++' .state/rescue.txt > "pids/$mode.txt"
  other=$([ "$mode" = full ] && echo test || echo full); : > "pids/$other.txt"
  rm -rf "$dl"
fi
count="$(grep -c . "pids/$mode.txt" || true)"
echo "${who^} machine: ${count:-0} PIDs ($mode)."
echo "count=${count:-0}" >> "${GITHUB_OUTPUT:-/dev/null}"
