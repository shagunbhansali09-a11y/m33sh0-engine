#!/usr/bin/env bash
# Crawl through the home PC (Tailscale exit node), so Meesho sees a home connection.
#   check  after joining: keep the exit node if it works, otherwise drop it and crawl anyway
#   watch  background: if the PC goes offline mid-crawl, drop it so the crawl can carry on
#   leave  stop using it (keeps large uploads off the home connection)
# Logs here are public: print the country only, never an address.
set -uo pipefail

country() { curl -s --max-time 20 https://ipinfo.io/country | tr -cd 'A-Z' | head -c 2 || true; }
online() { curl -s -o /dev/null --max-time 10 https://www.gstatic.com/generate_204; }
leave() { command -v tailscale > /dev/null || return 0; sudo timeout 60 tailscale set --exit-node= || sudo timeout 60 tailscale down; }

case "${1:-}" in
  check)
    if command -v tailscale > /dev/null; then
      # The lookup can fail for a moment just after joining, so try a few times.
      for try in 1 2 3 4 5; do
        c="$(country)"
        if [ "$c" = IN ]; then
          echo "Exit node: crawling through the home PC (country: IN)."
          nohup "$0" watch > /tmp/exit_node_watch.log 2>&1 &
          exit 0
        fi
        [ "$try" = 5 ] || sleep 10
      done
    fi
    leave || true
    echo "::warning::The home PC is not reachable (off, asleep or Tailscale problem); crawling on GitHub's own connection."
    ;;
  watch)
    fails=0
    while sleep 20; do
      if online; then fails=0; else fails=$(( fails + 1 )); fi
      if [ "$fails" -ge 3 ]; then
        echo "$(date -u +%T) home PC stopped responding; switching to GitHub's own connection."
        leave && exit 0
        fails=0
      fi
    done
    ;;
  leave)
    pkill -f "exit_node.sh watch" || true
    if [ -s /tmp/exit_node_watch.log ]; then echo "::warning::$(tail -1 /tmp/exit_node_watch.log)"; fi
    leave || true
    ;;
  *) echo "usage: $0 check|watch|leave" >&2; exit 2 ;;
esac
exit 0
