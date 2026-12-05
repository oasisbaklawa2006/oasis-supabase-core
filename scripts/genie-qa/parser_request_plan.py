"""Offline fixture digest report: no network, credentials, sessions or writes to QA."""
import json
import sys
from pathlib import Path

from parser_authenticated_smoke import approved_request_digests


def main():
    if len(sys.argv) != 3:
        raise SystemExit("Usage: parser_request_plan.py FIXTURE_DIR APPROVED_MANIFEST_SHA256")
    print(json.dumps(approved_request_digests(Path(sys.argv[1]), sys.argv[2]), sort_keys=True))


if __name__ == "__main__":
    main()
