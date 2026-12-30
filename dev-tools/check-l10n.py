#!/usr/bin/env python3
"""Dual-mode L10n validator: supports both Resources/l10n/*.json and legacy Sources/Shared/L10n*.swift."""
import json
import os
import re
import sys

ROOT = sys.argv[1] if len(sys.argv) > 1 else "."
JSON_DIR = os.path.join(ROOT, "Resources", "l10n")
LANGS = ["en", "ja", "ko", "de", "fr", "es"]

def load_tables():
    if os.path.isdir(JSON_DIR) and os.path.isfile(os.path.join(JSON_DIR, "en.json")):
        tables = {}
        for code in LANGS:
            p = os.path.join(JSON_DIR, f"{code}.json")
            if not os.path.isfile(p):
                print(f"ERROR: missing {p}", file=sys.stderr)
                sys.exit(1)
            with open(p, "r", encoding="utf-8") as f:
                tables[code] = json.load(f)
        return "json", tables
    # Fallback to legacy Swift tables if JSON directory not present
    pair_re = re.compile(r'^\s*"((?:[^"\\]|\\.)*)"\s*:\s*"((?:[^"\\]|\\.)*)"\s*,?')
    tables = {}
    for code in LANGS:
        p = os.path.join(ROOT, "Sources", "Shared", f"L10n{code.upper()}.swift")
        if not os.path.isfile(p):
            print(f"ERROR: missing {p}", file=sys.stderr)
            sys.exit(1)
        d = {}
        with open(p, "r", encoding="utf-8") as f:
            for line in f:
                m = pair_re.match(line)
                if m:
                    d[m.group(1)] = m.group(2)
        tables[code] = d
    return "swift", tables

mode, tables = load_tables()
ref = set(tables["en"].keys())
errors = 0
for code in LANGS[1:]:
    cur = set(tables[code].keys())
    missing = ref - cur
    extra = cur - ref
    if missing:
        print(f"ERROR [{code}]: missing {len(missing)} keys (e.g. {list(missing)[:3]})", file=sys.stderr)
        errors += 1
    if extra:
        print(f"ERROR [{code}]: extra {len(extra)} keys (e.g. {list(extra)[:3]})", file=sys.stderr)
        errors += 1

if errors:
    sys.exit(1)
print(f"PASS check-l10n ({mode}): {len(LANGS)} languages x {len(ref)} keys aligned.")
