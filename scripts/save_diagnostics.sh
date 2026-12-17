#!/usr/bin/env bash
# Pack diagnostics (screenshots, screen layout, Android logs, run logs) and upload them to the
# PRIVATE repo (release "debug"). Nothing goes to the public repo. Never fails the run.
set -uo pipefail
name="$1"
cd "$(dirname "$0")/.." || exit 0
[ -d logs ] || exit 0
tar -czf "/tmp/$name.tar.gz" logs .state/*.txt output/*.csv 2>/dev/null; [ -s "/tmp/$name.tar.gz" ] || exit 0
gh release view debug >/dev/null 2>&1 || gh release create debug --prerelease \
  --title "Crawl diagnostics (private)" --notes "Screenshots and logs from crawl runs, for troubleshooting." >/dev/null 2>&1
gh release upload debug "/tmp/$name.tar.gz" --clobber >/dev/null 2>&1 && echo "Diagnostics saved privately as $name.tar.gz"
exit 0
