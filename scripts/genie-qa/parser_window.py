"""Verify a bounded, independently authored QA exclusive writer attestation."""
import argparse
import datetime as dt
import json
import os
import re
import sys
from pathlib import Path

from negative_http_transport import Denied, require


def validate(comment, env, now, min_seconds=0):
    require(isinstance(comment, dict), "WINDOW_COMMENT_INVALID")
    require(comment.get("issue_url") == "https://api.github.com/repos/oasisbaklawa2006/oasis-supabase-core/issues/495",
            "WINDOW_WRONG_ISSUE")
    require(comment.get("user", {}).get("login") == env.get("QA_WINDOW_APPROVER")
            and bool(env.get("QA_WINDOW_APPROVER")), "WINDOW_WRONG_APPROVER")
    require(comment.get("created_at") == comment.get("updated_at"), "WINDOW_EDITED")
    body = comment.get("body")
    require(isinstance(body, str), "WINDOW_BODY_INVALID")
    lines = body.splitlines()
    require(lines.count("QA-PARSER-EXCLUSIVE-WINDOW") == 1, "WINDOW_BINDING_INVALID")
    require(lines.count("MAIN-MERGE-FREEZE") == 1, "WINDOW_MERGE_FREEZE_REQUIRED")
    if env.get("REPLACE_HELD") == "true":
        marker = ("QA-PARSER-V16-REPLACEMENT-APPROVED" if env.get("QA_REPLACEMENT_V16") == "true"
                  else "QA-PARSER-V11-REPLACEMENT-APPROVED")
        require(lines.count(marker) == 1,
                "WINDOW_REPLACEMENT_APPROVAL_REQUIRED")
    for prefix, value in (("release_sha=", env["RELEASE_SHA"]), ("preflight_run=", env["PRIOR_RUN"])):
        bindings = [line for line in lines if line.startswith(prefix)]
        require(bindings == [prefix + value], "WINDOW_BINDING_INVALID")
    expiry = [line.removeprefix("expires_at=") for line in lines if line.startswith("expires_at=")]
    require(len(expiry) == 1 and re.fullmatch(r"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z", expiry[0]) is not None,
            "WINDOW_EXPIRY_INVALID")
    created = dt.datetime.fromisoformat(comment["created_at"].replace("Z", "+00:00"))
    expires = dt.datetime.fromisoformat(expiry[0].replace("Z", "+00:00"))
    require(created <= now < expires and expires-created <= dt.timedelta(hours=1),
            "WINDOW_EXPIRED_OR_TOO_LONG")
    require(0 <= min_seconds <= 900 and (expires-now).total_seconds() >= min_seconds,
            "WINDOW_INSUFFICIENT_TIME")
    return expiry[0]


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--min-seconds", type=int, default=0)
    parser.add_argument("--deadline-file", type=Path)
    args = parser.parse_args()
    expires = validate(json.load(sys.stdin), os.environ, dt.datetime.now(dt.timezone.utc),
                       args.min_seconds)
    if args.deadline_file:
        if args.min_seconds:
            with args.deadline_file.open("x", encoding="utf-8") as handle:
                handle.write(expires + "\n")
        else:
            require(args.deadline_file.read_text(encoding="utf-8") == expires + "\n",
                    "WINDOW_DEADLINE_CHANGED")
    print("QA_EXCLUSIVE_WINDOW_ATTESTATION_PASS")


if __name__ == "__main__":
    try:
        main()
    except Denied as exc:
        print("QA_EXCLUSIVE_WINDOW_STOP:" + str(exc))
        raise SystemExit(1) from None
    except Exception:
        print("QA_EXCLUSIVE_WINDOW_STOP:INVALID_EVIDENCE")
        raise SystemExit(1) from None
