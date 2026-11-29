#!/usr/bin/env bash
# Shut the emulator down cleanly so app data (the Meesho login) is written to the AVD disk.
set -euo pipefail
# shellcheck source=scripts/_common.sh
source "$(dirname "$0")/_common.sh"
stop_emulator
