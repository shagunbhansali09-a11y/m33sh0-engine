#!/usr/bin/env python3
"""Helpers for crawl retry rounds.

  crawl_merge.py remaining LIST OUT CSV...   PIDs in LIST that no CSV has a row for (in LIST order)
  crawl_merge.py combine OUT CSV...          one CSV: first file's header, all files' rows
  crawl_merge.py pids CSV                    print the PID of every row
  crawl_merge.py remaining-pids LIST OUT DONE   PIDs in LIST not listed in DONE
"""
import csv
import re
import sys


def read(path):
    with open(path, newline="", encoding="utf-8-sig", errors="replace") as f:
        rows = [r for r in csv.reader(f) if any(c.strip() for c in r)]
    return (rows[0], rows[1:]) if rows else ([], [])


def pid_of(text):
    m = re.search(r"(\d{6,})", text or "")
    return m.group(1) if m else (text or "").strip()


def main():
    cmd, args = sys.argv[1], sys.argv[2:]
    if cmd == "remaining":
        lst, out, csvs = args[0], args[1], args[2:]
        done = set()
        for c in csvs:
            header, rows = read(c)
            col = next((i for i, h in enumerate(header) if h.strip().lower() in ("sku", "pid")), 0)
            done.update(pid_of(r[col]) for r in rows if len(r) > col)
        with open(lst, encoding="utf-8") as f:
            items = [l.strip() for l in f if l.strip() and not l.startswith("#")]
        left = [i for i in items if pid_of(i) not in done]
        with open(out, "w", encoding="utf-8") as f:
            f.write("".join(i + "\n" for i in left))
        print(f"{len(items) - len(left)} done, {len(left)} remaining")
    elif cmd == "pids":
        header, rows = read(args[0])
        col = next((i for i, h in enumerate(header) if h.strip().lower() in ("sku", "pid")), 0)
        for r in rows:
            if len(r) > col and pid_of(r[col]):
                print(pid_of(r[col]))
    elif cmd == "remaining-pids":
        lst, out, done_file = args[0], args[1], args[2]
        with open(done_file, encoding="utf-8") as f:
            done = {l.strip() for l in f if l.strip()}
        with open(lst, encoding="utf-8") as f:
            items = [l.strip() for l in f if l.strip() and not l.startswith("#")]
        left = [i for i in items if pid_of(i) not in done]
        with open(out, "w", encoding="utf-8") as f:
            f.write("".join(i + "\n" for i in left))
        print(f"{len(items) - len(left)} done, {len(left)} remaining")
    elif cmd == "combine":
        out, csvs = args[0], args[1:]
        header, all_rows = None, []
        for c in csvs:
            h, rows = read(c)
            header = header or h
            all_rows.extend(rows)
        with open(out, "w", newline="", encoding="utf-8") as f:
            w = csv.writer(f)
            if header:
                w.writerow(header)
            w.writerows(all_rows)
        print(f"combined {len(csvs)} files, {len(all_rows)} rows")
    else:
        sys.exit("unknown command")


if __name__ == "__main__":
    main()
