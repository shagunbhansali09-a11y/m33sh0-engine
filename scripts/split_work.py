#!/usr/bin/env python3
"""Helpers for taking over the end of a crawl machine's list while it is still running.

  split_work.py tail LIST MARGIN MIN_TAIL   prints the first PID of the tail a standby may take,
                                            or exits 1 if the list is too short to split
  split_work.py from LIST CUT OUT           writes the PIDs of LIST from CUT to the end
  split_work.py before LIST CUT OUT         writes the PIDs of LIST before CUT
  split_work.py keep LIST ALLOWED OUT       writes the PIDs of LIST that are also in ALLOWED

The tail is at most half of what is left, and it always starts at least MARGIN PIDs after the
start of the list, so the batch the machine is crawling (and the next one) are never handed over.
"""
import re
import sys


def pid_of(text):
    m = re.search(r"(\d{6,})", text or "")
    return m.group(1) if m else (text or "").strip()


def items(path):
    with open(path, encoding="utf-8") as f:
        return [pid_of(l) for l in f if l.strip() and not l.lstrip().startswith("#")]


def write(path, pids):
    with open(path, "w", encoding="utf-8") as f:
        f.write("".join(p + "\n" for p in pids))


def main():
    cmd, a = sys.argv[1], sys.argv[2:]
    if cmd == "tail":
        pids = items(a[0])
        margin, min_tail = int(a[1]), int(a[2])
        n = len(pids)
        tail = min(n // 2, n - margin)
        if tail < min_tail:
            sys.exit(1)
        print(pids[n - tail])
    elif cmd == "from":
        pids = items(a[0])
        if a[1] not in pids:
            sys.exit(1)
        write(a[2], pids[pids.index(a[1]):])
    elif cmd == "before":
        pids = items(a[0])
        if a[1] not in pids:
            sys.exit(1)
        write(a[2], pids[:pids.index(a[1])])
    elif cmd == "keep":
        allowed = set(items(a[1]))
        write(a[2], [p for p in items(a[0]) if p in allowed])
    else:
        sys.exit("unknown command")


if __name__ == "__main__":
    main()
