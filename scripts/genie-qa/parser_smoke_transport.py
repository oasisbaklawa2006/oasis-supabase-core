"""Unprivileged fixed smoke step. No management, database or admin credentials."""
import datetime as dt
import os
from pathlib import Path
import re
import signal

import parser_authenticated_smoke as smoke
import parser_smoke_state as state
import parser_final_smoke as final_smoke
import parser_followup_contract as followup
from negative_http_transport import Denied, require

AUTH = "AUTHORIZE-GENIE-QA-SIX-SLOT-PAID-SMOKE"
REPO = "oasisbaklawa2006/oasis-supabase-core"
WORKFLOW = REPO + "/.github/workflows/genie-qa-parser-smoke.yml@refs/heads/main"
UUID = r"[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}"
SHA = r"[0-9a-f]{40}"
# The probe window gate. The lifecycle derives its commit-to-transport handoff
# margin from these values, so the two cannot drift apart.
PROBE_MIN_SECONDS = 1000
DEADLINE_RESERVE = 30
PROBE_MAX_WINDOW = 1380
PROBE_ALARM_SECONDS = 1100
PRIVILEGED = ("GH_TOKEN", "GITHUB_TOKEN", "SUPABASE_ACCESS_TOKEN", "QA_DATABASE_URL",
              "QA_CA_CERT_PEM", "QA_SMOKE_SERVICE_ROLE_JWT", "QA_GEMINI_APPROVED_DIGEST",
              "QA_CREDENTIAL_TAG_KEY", "GEMINI_API_KEY", "OPENAI_API_KEY",
              "SUPABASE_SERVICE_ROLE_KEY", "QA_APPROVED_ACCESS_DIGEST")


def validate_context(env):
    require(not any(env.get(name) for name in PRIVILEGED)
            and not any(name.startswith("PG") for name in env),
            "QA_SMOKE_PRIVILEGED_ENV_DENIED")
    require(env.get("GITHUB_ACTIONS") == "true"
            and env.get("GITHUB_EVENT_NAME") == "workflow_dispatch"
            and env.get("GITHUB_REPOSITORY") == REPO
            and env.get("GITHUB_REF") == "refs/heads/main"
            and env.get("GITHUB_WORKFLOW_REF") == WORKFLOW
            and re.fullmatch(SHA, env.get("EXPECTED_SHA", ""))
            and env.get("GITHUB_WORKFLOW_SHA") == env.get("GITHUB_SHA") == env.get("EXPECTED_SHA")
            and env.get("QA_AUTHORIZATION") in (AUTH, followup.AUTH, final_smoke.FIVE_AUTH)
            and env.get("GENIE_QA_SYNTHETIC_SMOKE_APPROVED") == "true"
            and re.fullmatch(UUID, env.get("QA_SMOKE_RUN_ID", "")),
            "QA_SMOKE_TRANSPORT_SCOPE_DENIED")
    require(final_smoke.five(env) == (env.get("QA_AUTHORIZATION") == final_smoke.FIVE_AUTH),
            "QA_FIVE_SLOT_EXPLICIT_AUTHORIZATION_REQUIRED")
    require(env.get("QA_AUTHORIZATION") != followup.AUTH or env.get("QA_SMOKE_RUN_ID") == followup.FOLLOWUP_RUN,
            "QA_FOLLOWUP_FIXED_RUN_REQUIRED")
    require(env.get("QA_SMOKE_RUN_ID") != followup.FOLLOWUP_RUN or env.get("QA_AUTHORIZATION") == followup.AUTH,
            "QA_FOLLOWUP_EXPLICIT_AUTHORIZATION_REQUIRED")


def session_data(path, env):
    data = state.read(path, "sessions.json")
    require(set(data) == {"run_id", "release_sha", "expires_at", "sessions"}
            and data["run_id"] == env["QA_SMOKE_RUN_ID"]
            and data["release_sha"] == env["EXPECTED_SHA"],
            "QA_SMOKE_HANDOFF_BINDING_INVALID")
    sessions = data["sessions"]
    require(isinstance(sessions, list) and len(sessions) == 3
            and all(isinstance(row, list) and len(row) == 2
                    and isinstance(row[0], str) and re.fullmatch(UUID, row[0])
                    and isinstance(row[1], str) and len(row[1]) <= 8192
                    and re.fullmatch(r"[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+", row[1])
                    for row in sessions)
            and len({row[0] for row in sessions}) == 3
            and len({row[1] for row in sessions}) == 3,
            "QA_SMOKE_HANDOFF_SESSIONS_INVALID")
    expires = data["expires_at"]
    require(isinstance(expires, str)
            and re.fullmatch(r"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z", expires),
            "QA_SMOKE_HANDOFF_EXPIRY_INVALID")
    try:
        expiry = dt.datetime.strptime(expires, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=dt.timezone.utc)
    except ValueError:
        raise Denied("QA_SMOKE_HANDOFF_EXPIRY_INVALID") from None
    return sessions, expiry


def interrupted(signum, frame):
    raise Denied("QA_SMOKE_TRANSPORT_DEADLINE")


def main():
    env = os.environ
    validate_context(env)
    require((smoke.ROOT / ".git/HEAD").read_text().strip() == env["EXPECTED_SHA"],
            "QA_SMOKE_TRANSPORT_CHECKOUT_DRIFT")
    path = state.directory(env)
    sessions, expiry = session_data(path, env)
    remaining = int((expiry - dt.datetime.now(dt.timezone.utc)).total_seconds()) - DEADLINE_RESERVE
    require(PROBE_MIN_SECONDS <= remaining <= PROBE_MAX_WINDOW, "QA_SMOKE_WINDOW_TOO_SHORT_OR_INVALID")
    signal.signal(signal.SIGALRM, interrupted)
    signal.alarm(min(PROBE_ALARM_SECONDS, remaining))
    try:
        options = {"wav_timeout": 155} if final_smoke.selected(env) else {}
        if final_smoke.five(env):
            options = {"include_wav": False}
        smoke.run_probes(env["QA_PUBLISHABLE_KEY"], tuple(row[1] for row in sessions),
                         Path(env["QA_SYNTHETIC_FIXTURE_DIR"]),
                         env["QA_APPROVED_MANIFEST_SHA256"], approved=True, **options)
    finally:
        signal.alarm(0)


if __name__ == "__main__":
    try:
        main()
    except Denied as exc:
        print("QA_SMOKE_TRANSPORT_STOP:" + str(exc), flush=True)
        raise SystemExit(1) from None
    except Exception:
        print("QA_SMOKE_TRANSPORT_STOP:UNEXPECTED_FAILURE", flush=True)
        raise SystemExit(1) from None
