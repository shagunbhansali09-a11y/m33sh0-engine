#!/usr/bin/env bash
# Fetch the newest crawler APK from the PRIVATE repo (apks/crawler/*.apk) into apks/crawler/.
# CRAWLER_APK_REF (optional) = branch to read it from. Prints the file name only.
set -euo pipefail
cd "$(dirname "$0")/.."
q=""; [ -z "${CRAWLER_APK_REF:-}" ] || q="?ref=$CRAWLER_APK_REF"
name="$(gh api "repos/$GH_REPO/contents/apks/crawler$q" --jq '.[] | select(.name | endswith(".apk")) | .name' 2>/dev/null | sort -V | tail -1 || true)"
[ -n "$name" ] || { echo "No crawler APK in the private repo."; exit 1; }
mkdir -p apks/crawler
rm -f apks/crawler/*.apk
gh api "repos/$GH_REPO/contents/apks/crawler/$name$q" -H "Accept: application/vnd.github.raw" > "apks/crawler/$name"
[ -s "apks/crawler/$name" ] || { echo "Download of $name failed."; exit 1; }
echo "Crawler APK: $name"
