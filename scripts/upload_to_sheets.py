#!/usr/bin/env python3
"""Upload a crawl CSV to Google Sheets.

Auth (from environment / Codespaces Secrets):
  1. Service account (primary): GOOGLE_SERVICE_ACCOUNT_B64, GOOGLE_SHEET_ID,
     optional GOOGLE_SHEET_TAB (default: first worksheet).
  2. Apps Script webhook (fallback): GSHEETS_WEBHOOK_URL, used only when
     GOOGLE_SERVICE_ACCOUNT_B64 is not set.

If row 1 of the target tab is empty, the CSV header is written first;
otherwise only data rows are appended. A file that was already uploaded
(same content) is skipped unless --force is given.

Usage:
  python3 scripts/upload_to_sheets.py [--csv PATH] [--tab NAME] [--dry-run] [--force]
"""

import argparse
import base64
import csv
import hashlib
import json
import os
import random
import sys
import time
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
OUTPUT_DIR = REPO_ROOT / "output"
LEDGER = OUTPUT_DIR / ".uploaded.txt"
CHUNK_ROWS = 500
MAX_TRIES = 6
RETRY_STATUS = {408, 429, 500, 502, 503, 504}


class TransientError(Exception):
    """An error worth retrying (rate limit, 5xx, network)."""


class ConfigError(Exception):
    """Missing or invalid configuration."""


def with_retries(fn, what):
    delay = 2.0
    for attempt in range(1, MAX_TRIES + 1):
        try:
            return fn()
        except TransientError as exc:
            if attempt == MAX_TRIES:
                raise RuntimeError(f"{what} failed after {MAX_TRIES} tries: {exc}") from exc
            wait = delay + random.uniform(0, 1)
            print(f"  {what}: {exc}; retrying in {wait:.0f}s ({attempt}/{MAX_TRIES - 1})", file=sys.stderr)
            time.sleep(wait)
            delay = min(delay * 2, 64)
    return None


def newest_csv():
    files = [p for p in OUTPUT_DIR.rglob("*.csv") if p.is_file()]
    if not files:
        raise ConfigError(f"No --csv given and no CSV files found in {OUTPUT_DIR}")
    return max(files, key=lambda p: p.stat().st_mtime)


def read_csv(path):
    with open(path, newline="", encoding="utf-8-sig", errors="replace") as f:
        rows = [r for r in csv.reader(f) if any(c.strip() for c in r)]
    if not rows:
        return [], []
    return rows[0], rows[1:]


def file_sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for block in iter(lambda: f.read(1 << 20), b""):
            h.update(block)
    return h.hexdigest()


def already_uploaded(digest):
    if not LEDGER.exists():
        return False
    return any(line.split(" ", 1)[0] == digest for line in LEDGER.read_text().splitlines())


def record_upload(digest, path, target):
    OUTPUT_DIR.mkdir(parents=True, exist_ok=True)
    stamp = time.strftime("%Y-%m-%d %H:%M:%S")
    with open(LEDGER, "a") as f:
        f.write(f"{digest} {stamp} {target} {path.name}\n")


def chunks(rows, size):
    for i in range(0, len(rows), size):
        yield rows[i:i + size]


# ---------------------------------------------------------------- service account

def load_service_account(raw):
    raw = raw.strip()
    try:
        text = raw if raw.startswith("{") else base64.b64decode(raw).decode("utf-8")
        info = json.loads(text)
    except (ValueError, UnicodeDecodeError) as exc:
        raise ConfigError("GOOGLE_SERVICE_ACCOUNT_B64 is not valid base64 of a service account JSON key") from exc
    if info.get("type") != "service_account" or "client_email" not in info:
        raise ConfigError("GOOGLE_SERVICE_ACCOUNT_B64 does not contain a service account key")
    return info


def upload_service_account(header, rows, tab):
    import gspread
    import requests

    sheet_id = os.environ.get("GOOGLE_SHEET_ID", "").strip()
    if not sheet_id:
        raise ConfigError("GOOGLE_SHEET_ID is not set")
    info = load_service_account(os.environ["GOOGLE_SERVICE_ACCOUNT_B64"])

    def call(fn):
        def inner():
            try:
                return fn()
            except gspread.exceptions.APIError as exc:
                code = getattr(getattr(exc, "response", None), "status_code", None)
                if code in RETRY_STATUS:
                    raise TransientError(f"HTTP {code}") from exc
                if code == 403:
                    raise ConfigError(
                        f"Permission denied. Share the sheet with {info['client_email']} as Editor."
                    ) from exc
                if code == 404:
                    raise ConfigError(f"Spreadsheet {sheet_id} not found (check GOOGLE_SHEET_ID).") from exc
                raise
            except (requests.ConnectionError, requests.Timeout) as exc:
                raise TransientError(type(exc).__name__) from exc
        return inner

    gc = gspread.service_account_from_dict(info)
    sh = with_retries(call(lambda: gc.open_by_key(sheet_id)), "open spreadsheet")
    if tab:
        try:
            ws = with_retries(call(lambda: sh.worksheet(tab)), "open tab")
        except gspread.exceptions.WorksheetNotFound:
            print(f"  Tab '{tab}' not found; creating it.")
            ws = with_retries(
                call(lambda: sh.add_worksheet(title=tab, rows=1000, cols=max(26, len(header)))), "create tab"
            )
    else:
        ws = with_retries(call(lambda: sh.get_worksheet(0)), "open first tab")

    first_row = with_retries(call(lambda: ws.row_values(1)), "read header row")
    payload = list(rows)
    if not any(c.strip() for c in first_row):
        payload = [header] + payload
        print("  Row 1 is empty; writing the header first.")
    elif [c.strip() for c in first_row[:len(header)]] != [c.strip() for c in header]:
        print("  WARNING: the sheet's header row differs from the CSV header; appending anyway.", file=sys.stderr)

    sent = 0
    for part in chunks(payload, CHUNK_ROWS):
        with_retries(
            call(lambda part=part: ws.append_rows(part, value_input_option="USER_ENTERED", table_range="A1")),
            "append rows",
        )
        sent += len(part)
        print(f"  appended {sent}/{len(payload)} rows")
    return ws.title


# ---------------------------------------------------------------- webhook

def upload_webhook(header, rows, tab, source_name):
    import requests

    url = os.environ["GSHEETS_WEBHOOK_URL"].strip()
    batches = list(chunks(rows, CHUNK_ROWS))

    def post(body):
        def inner():
            try:
                r = requests.post(url, json=body, timeout=90)
            except (requests.ConnectionError, requests.Timeout) as exc:
                raise TransientError(type(exc).__name__) from exc
            if r.status_code in RETRY_STATUS:
                raise TransientError(f"HTTP {r.status_code}")
            if r.status_code >= 400:
                raise RuntimeError(f"Webhook returned HTTP {r.status_code}: {r.text[:300]}")
            try:
                data = r.json()
            except ValueError:
                if "<html" in r.text[:500].lower():
                    raise RuntimeError(
                        "Webhook returned an HTML page instead of JSON; check the Apps Script deployment "
                        "(Execute as: Me, Who has access: Anyone)."
                    )
                return None
            if isinstance(data, dict) and data.get("ok") is False:
                raise RuntimeError(f"Webhook error: {data.get('error')}")
            return data
        return inner

    for i, part in enumerate(batches, 1):
        body = {
            "tab": tab or "",
            "headers": header,
            "header": header,
            "rows": part,
            "batch": i,
            "batches": len(batches),
            "source": source_name,
        }
        with_retries(post(body), f"webhook batch {i}/{len(batches)}")
        print(f"  sent batch {i}/{len(batches)} ({len(part)} rows)")
    return tab or "(first tab)"


# ---------------------------------------------------------------- main

def main():
    ap = argparse.ArgumentParser(description="Upload a crawl CSV to Google Sheets.")
    ap.add_argument("--csv", help="CSV file to upload (default: newest CSV in ./output/)")
    ap.add_argument("--tab", help="Worksheet name (default: GOOGLE_SHEET_TAB, else the first tab)")
    ap.add_argument("--dry-run", action="store_true", help="Parse the CSV and show what would be uploaded")
    ap.add_argument("--force", action="store_true", help="Upload even if this file was uploaded before")
    args = ap.parse_args()

    started = time.time()
    try:
        path = Path(args.csv).expanduser().resolve() if args.csv else newest_csv()
        if not path.is_file():
            raise ConfigError(f"CSV not found: {path}")
        header, rows = read_csv(path)
        if not header or not rows:
            print(f"Skipping {path.name}: no data rows.")
            return 0

        tab = (args.tab or os.environ.get("GOOGLE_SHEET_TAB", "")).strip() or None
        digest = file_sha256(path)
        if args.dry_run:
            print(f"[dry run] {path.name}: {len(rows)} data rows, {len(header)} columns")
            print(f"[dry run] header: {header}")
            print(f"[dry run] target tab: {tab or '(first tab)'}; already uploaded: {already_uploaded(digest)}")
            return 0
        if already_uploaded(digest) and not args.force:
            print(f"Skipping {path.name}: already uploaded (use --force to upload again).")
            return 0

        if os.environ.get("GOOGLE_SERVICE_ACCOUNT_B64", "").strip():
            mode = "service account"
            print(f"Uploading {path.name} ({len(rows)} rows) via {mode}...")
            target = upload_service_account(header, rows, tab)
        elif os.environ.get("GSHEETS_WEBHOOK_URL", "").strip():
            mode = "Apps Script webhook"
            print(f"Uploading {path.name} ({len(rows)} rows) via {mode}...")
            target = upload_webhook(header, rows, tab, path.name)
        else:
            raise ConfigError(
                "No Sheets credentials. Set GOOGLE_SERVICE_ACCOUNT_B64 + GOOGLE_SHEET_ID, "
                "or GSHEETS_WEBHOOK_URL, as Codespaces Secrets."
            )

        record_upload(digest, path, target)
        print(f"Done: {len(rows)} rows from {path.name} -> tab '{target}' ({mode}) in {time.time() - started:.1f}s")
        return 0
    except ConfigError as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 1
    except Exception as exc:  # noqa: BLE001 - print a clean message instead of a traceback
        print(f"ERROR: upload failed: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
