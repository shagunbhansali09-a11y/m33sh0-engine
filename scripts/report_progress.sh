#!/usr/bin/env bash
# Upload this machine's list of PIDs still to crawl to the PRIVATE repo (release "runs"),
# so the rescue step knows exactly what's left even if this machine dies. Never fails the run.
set -uo pipefail
src="$1"
[ -n "${PROGRESS_KEY:-}" ] && [ -f "$src" ] || exit 0
tmp="$(mktemp -d)"
cp "$src" "$tmp/$PROGRESS_KEY.txt"
for _ in 1 2 3; do
  gh release upload runs "$tmp/$PROGRESS_KEY.txt" --clobber >/dev/null 2>&1 && break
  sleep 5
done
rm -rf "$tmp"
exit 0
