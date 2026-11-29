#!/usr/bin/env python3
"""Read or edit an Android SharedPreferences XML file (used for the crawler app's settings).

  crawler_prefs.py get FILE KEY
  crawler_prefs.py apply IN OUT [--set KEY=VALUE] [--set-file KEY=PATH] [--bool KEY=true|false] [--remove KEY]
  crawler_prefs.py tap-target DUMP.xml TEXT      (prints "x y" of the first node whose text contains TEXT)

A missing or empty IN file is treated as an empty <map/>.
"""

import argparse
import re
import sys
import xml.etree.ElementTree as ET
from pathlib import Path


def load(path):
    p = Path(path)
    if not p.is_file() or not p.read_text(encoding="utf-8", errors="replace").strip():
        return ET.Element("map")
    root = ET.fromstring(p.read_text(encoding="utf-8", errors="replace"))
    if root.tag != "map":
        raise SystemExit(f"{path}: not a SharedPreferences file")
    return root


def find(root, key):
    for el in root:
        if el.get("name") == key:
            return el
    return None


def put(root, key, tag, value):
    el = find(root, key)
    if el is not None:
        root.remove(el)
    el = ET.SubElement(root, tag, {"name": key})
    if tag == "string":
        el.text = value
    else:
        el.set("value", value)


def read_list_file(path):
    lines = []
    for line in Path(path).read_text(encoding="utf-8-sig").splitlines():
        line = line.strip()
        if line and not line.startswith("#"):
            lines.append(line)
    return "\n".join(lines)


def cmd_get(args):
    el = find(load(args.file), args.key)
    if el is None:
        return 1
    sys.stdout.write(el.text or "" if el.tag == "string" else el.get("value", ""))
    return 0


def cmd_apply(args):
    root = load(args.inp)
    for item in args.set or []:
        k, _, v = item.partition("=")
        put(root, k, "string", v)
    for item in args.set_file or []:
        k, _, path = item.partition("=")
        put(root, k, "string", read_list_file(path))
    for item in args.bool or []:
        k, _, v = item.partition("=")
        put(root, k, "boolean", "true" if v.lower() in ("1", "true", "yes", "on") else "false")
    for k in args.remove or []:
        el = find(root, k)
        if el is not None:
            root.remove(el)
    body = ET.tostring(root, encoding="unicode")
    Path(args.out).write_text("<?xml version='1.0' encoding='utf-8' standalone='yes' ?>\n" + body + "\n", encoding="utf-8")
    return 0


def cmd_tap_target(args):
    root = ET.parse(args.dump).getroot()
    for node in root.iter("node"):
        text = (node.get("text") or "") + " " + (node.get("content-desc") or "")
        if args.text.lower() in text.lower():
            m = re.match(r"\[(\d+),(\d+)\]\[(\d+),(\d+)\]", node.get("bounds", ""))
            if m:
                x1, y1, x2, y2 = map(int, m.groups())
                print((x1 + x2) // 2, (y1 + y2) // 2)
                return 0
    return 1


def main():
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="cmd", required=True)
    g = sub.add_parser("get"); g.add_argument("file"); g.add_argument("key")
    a = sub.add_parser("apply"); a.add_argument("inp"); a.add_argument("out")
    a.add_argument("--set", action="append"); a.add_argument("--set-file", action="append")
    a.add_argument("--bool", action="append"); a.add_argument("--remove", action="append")
    t = sub.add_parser("tap-target"); t.add_argument("dump"); t.add_argument("text")
    args = ap.parse_args()
    return {"get": cmd_get, "apply": cmd_apply, "tap-target": cmd_tap_target}[args.cmd](args)


if __name__ == "__main__":
    sys.exit(main())
