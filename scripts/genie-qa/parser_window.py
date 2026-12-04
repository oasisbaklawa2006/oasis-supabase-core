"""Verify a bounded, independently authored QA exclusive writer attestation."""
import datetime as dt
import json
import os
import re
import sys

from negative_http_transport import Denied, require


def validate(comment, env, now):
    require(isinstance(comment, dict), "WINDOW_COMMENT_INVALID")
    require(comment.get("issue_url") == "https://api.github.com/repos/oasisbaklawa2006/oasis-supabase-core/issues/495",
            "WINDOW_WRONG_ISSUE")
    require(comment.get("user", {}).get("login") == env.get("QA_WINDOW_APPROVER")
            and bool(env.get("QA_WINDOW_APPROVER")), "WINDOW_WRONG_APPROVER")
    require(comment.get("created_at") == comment.get("updated_at"), "WINDOW_EDITED")
    body = comment.get("body")
    require(isinstance(body, str), "WINDOW_BODY_INVALID")
    lines = body.splitlines()
    for line in ("QA-PARSER-EXCLUSIVE-WINDOW", "release_sha=" + env["RELEASE_SHA"],
                 "preflight_run=" + env["PRIOR_RUN"]):
        require(lines.count(line) == 1, "WINDOW_BINDING_INVALID")
    expiry = [line.removeprefix("expires_at=") for line in lines if line.startswith("expires_at=")]
    require(len(expiry) == 1 and re.fullmatch(r"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z", expiry[0]) is not None,
            "WINDOW_EXPIRY_INVALID")
    created = dt.datetime.fromisoformat(comment["created_at"].replace("Z", "+00:00"))
    expires = dt.datetime.fromisoformat(expiry[0].replace("Z", "+00:00"))
    require(created <= now < expires and expires-created <= dt.timedelta(hours=1),
            "WINDOW_EXPIRED_OR_TOO_LONG")


if __name__ == "__main__":
    try:
        validate(json.load(sys.stdin), os.environ, dt.datetime.now(dt.timezone.utc))
        print("QA_EXCLUSIVE_WINDOW_ATTESTATION_PASS")
    except Denied as exc:
        print("QA_EXCLUSIVE_WINDOW_STOP:" + str(exc))
        raise SystemExit(1) from None
    except Exception:
        print("QA_EXCLUSIVE_WINDOW_STOP:INVALID_EVIDENCE")
        raise SystemExit(1) from None
