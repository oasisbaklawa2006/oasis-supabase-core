#!/usr/bin/env python3
"""Validate Gate-4 QA secret metadata without retrieving or printing plaintext.
Supabase Management API's secret value field is a SHA-256 digest.
Unknown/duplicate/malformed metadata fails closed. Never changes secret values.
"""
import hashlib
import json
import re
import sys
from pathlib import Path

EASEBUZZ = (
    "QA_EASEBUZZ_ENABLED", "QA_EASEBUZZ_MERCHANT_KEY", "QA_EASEBUZZ_SALT",
    "QA_EASEBUZZ_FIXTURE_EMAIL", "QA_EASEBUZZ_FIXTURE_PHONE",
)
MEDIA = "AI_STUDIO_MEDIA_ALLOWED_ORIGIN"

def digest(value):
    return hashlib.sha256(value.encode("utf-8")).hexdigest()

def validate(rows, lane):
    if lane not in ("gate4a", "gate4b") or not isinstance(rows, list):
        raise ValueError("invalid lane or secret inventory")
    names = {}
    for row in rows:
        if not isinstance(row, dict) or not isinstance(row.get("name"), str):
            raise ValueError("invalid secret inventory")
        name = row["name"]
        if name in names:
            raise ValueError("duplicate secret inventory name")
        names[name] = row.get("value")
    def require(name):
        value = names.get(name)
        if not isinstance(value, str) or not re.fullmatch(r"[a-f0-9]{64}", value) or value == digest(""):
            raise ValueError("missing or invalid required QA secret metadata: " + name)
    require(MEDIA)
    if lane == "gate4a":
        if EASEBUZZ[0] in names and names[EASEBUZZ[0]] != digest("false"):
            raise ValueError("Gate-4A requires Easebuzz flag absent or exactly false")
        return
    for name in EASEBUZZ:
        require(name)
    if names[EASEBUZZ[0]] != digest("true"):
        raise ValueError("Gate-4B requires Easebuzz flag exactly true")

if __name__ == "__main__":
    try:
        validate(json.loads(Path(sys.argv[1]).read_text(encoding="utf-8")), sys.argv[2])
    except (ValueError, OSError, IndexError):
        # Only fixed diagnostic, never emit raw metadata/digests or exception content.
        raise SystemExit("GATE4_SECRET_POLICY_DENIED: check lane, enable flag and required secret names")
    print("GATE4_SECRET_POLICY_PASS=" + sys.argv[2])
