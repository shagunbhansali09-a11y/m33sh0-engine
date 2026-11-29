#!/usr/bin/env bash
# Upload this machine's list of PIDs still to crawl to the PRIVATE repo (release "runs"),
# so the rescue step knows exactly what's left even if this machine dies. Never fails the run.
# Each update is a NEW file (…-0001.txt, …-0002.txt); older ones are deleted only after the
# new one is uploaded, so a progress file always exists. An empty list is written as "# done"
# (GitHub rejects empty files).
set -uo pipefail
src="$1"
[ -n "${PROGRESS_KEY:-}" ] && [ -f "$src" ] || exit 0
seqf="${STATE_DIR:-.state}/progress_seq"; mkdir -p "$(dirname "$seqf")"
n=$(( $(cat "$seqf" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$seqf"
tmp="$(mktemp -d)"; name="$PROGRESS_KEY-$(printf '%04d' "$n").txt"
if grep -q . "$src"; then cp "$src" "$tmp/$name"; else echo "# done $(date -u +%FT%TZ)" > "$tmp/$name"; fi
ok=0
for _ in 1 2 3 4; do
  gh release upload runs "$tmp/$name" --clobber >/dev/null 2>&1 && { ok=1; break; }
  sleep 5
done
if [ "$ok" = 1 ] && [ "$n" -gt 1 ]; then
  for old in $(seq 1 $(( n - 1 ))); do
    gh release delete-asset runs "$PROGRESS_KEY-$(printf '%04d' "$old").txt" -y >/dev/null 2>&1 || true
  done
fi
rm -rf "$tmp"
exit 0
