"""Read-only preflight for the independently reviewed QA Gemini replacement."""
import datetime as dt
import hmac
import os
from pathlib import Path
import re
import tempfile

import negative_http_transport as neg
import parser_audio_diagnostic_contract as audio
import parser_audio_diagnostic_controls as control
import parser_audio_diagnostic_lifecycle as life
import parser_followup_catalog as census
import parser_smoke_lifecycle as smoke
import parser_smoke_state as state

BASE = "84079b5cdcafbf0d26f4c47a743c8643cce2fd03"
PREFLIGHT_SOURCE = "62f0248e2390c49457536755eca8f28d82bf1d23"
REVIEW = "7454572538"
REVIEW_SHA = "d4add89ea3f0688d47231e84069e8ceb7bc16b303d9dd43e594503a83276bada"
PROJECT = "gen-lang-client-0476206640"
WORKFLOW = ".github/workflows/genie-qa-gemini-rotation-preflight.yml"
APPROVAL = "Core#495:QA-PARSER-APPROVED:" + REVIEW


def context(env):
    owner = "oasisbaklawa2006"
    repo = owner + "/oasis-supabase-core"
    sha = env.get("EXPECTED_SHA", "")
    neg.require(
        env.get("GITHUB_ACTIONS") == "true"
        and env.get("GITHUB_EVENT_NAME") == "workflow_dispatch"
        and env.get("GITHUB_REPOSITORY") == repo
        and env.get("GITHUB_REF") == "refs/heads/main"
        and env.get("GITHUB_ACTOR") == env.get("GITHUB_TRIGGERING_ACTOR") == owner
        and env.get("GITHUB_RUN_ATTEMPT") == "1"
        and env.get("GITHUB_WORKFLOW_REF") == repo + "/" + WORKFLOW + "@refs/heads/main"
        and re.fullmatch(r"[0-9a-f]{40}", sha)
        and sha != BASE
        and env.get("GITHUB_SHA") == env.get("GITHUB_WORKFLOW_SHA") == sha,
        "ROTATION_CONTEXT_DENIED",
    )


def candidate_proof(env, review):
    control.lines(review, (
        "QA-GEMINI-FREE-TIER-ROTATION-SOURCE-APPROVED",
        "review_sha256=" + REVIEW_SHA,
        "baseline_sha=" + BASE,
        "qa_project=" + neg.REF,
        "provider_project=" + PROJECT,
        "key_project_binding=reviewed",
        "provider_retention_reviewed=true",
        "proof_reference=https://aistudio.google.com/u/1/projects",
        "billing_mode=free-tier-billing-disabled",
        "provider_cap_inr=0",
        "scope=source-only",
        "provider_requests_authorized_now=0",
    ))
    age = control.now() - control.utc(review["created_at"])
    neg.require(dt.timedelta(0) <= age <= dt.timedelta(hours=24), "ROTATION_REVIEW_STALE")
    digest = env.get("QA_CANDIDATE_DIGEST", "")
    nonce = control.field(review, "key_project_binding_nonce")
    proof = control.field(review, "key_project_binding_proof")
    neg.require(all(re.fullmatch(r"[0-9a-f]{64}", value) for value in (digest, nonce, proof)),
                "ROTATION_PAIRING_FIELDS_INVALID")
    expected = hmac.digest(bytes.fromhex(digest), audio.provider_proof_message(PROJECT, nonce), "sha256")
    neg.require(hmac.compare_digest(expected, bytes.fromhex(proof)), "ROTATION_PAIRING_MISMATCH")
    return digest


def proposed_inventory(current, candidate, tag_key):
    neg.require(re.fullmatch(r"[0-9a-f]{64}", tag_key)
                and not hmac.compare_digest(tag_key, candidate)
                and not hmac.compare_digest(current["GEMINI_API_KEY"], candidate),
                "ROTATION_REPLACEMENT_NOT_INDEPENDENT")
    replacement = {**current, "GEMINI_API_KEY": candidate}
    binding = f"genie-qa-credential-v1:{neg.REF}:{APPROVAL}:{candidate}"
    tag = hmac.digest(bytes.fromhex(tag_key), binding.encode(), "sha256").hex()
    return smoke.inventory_digest(replacement), tag


def collect(db_env, env, candidate):
    neg.scope(db_env)
    neg.require(neg.snapshot(db_env) == neg.BASELINE and not smoke.markers(db_env, audio.RUN),
                "ROTATION_PROTECTED_BASELINE_DRIFT")
    life.histories(db_env)
    audio.catalog(neg.db(census.CATALOG, db_env))
    current = life.held(0)
    before = audio.functions(neg.function_inventory(), 0)
    aggregate, tag = proposed_inventory(current, candidate, env["QA_CREDENTIAL_TAG_KEY"])
    # The version advance is a prediction for review, not an observed write.
    expected_after = [{**row, "version": row["version"] + 1} for row in before]
    return {
        "status": "read_only_candidate_verified_no_write",
        "source_sha": env["EXPECTED_SHA"],
        "review_comment": REVIEW,
        "review_sha256": REVIEW_SHA,
        "qa_project": neg.REF,
        "provider_project": PROJECT,
        "provider_cap_inr": 0,
        "protected_sha256": neg.BASELINE,
        "catalog_sha256": audio.BEFORE_CATALOG,
        "before_inventory_sha256": audio.HELD_INVENTORY_SHA,
        "expected_inventory_after_sha256": aggregate,
        "candidate_credential_tag": tag,
        "candidate_approval_reference": APPROVAL,
        "observed_functions": before,
        "expected_functions_after_one_update": expected_after,
        "provider_calls": 0,
    }


def main():
    env = os.environ
    context(env)
    neg.require(env["EXPECTED_SHA"] == PREFLIGHT_SOURCE, "ROTATION_CANDIDATE_PREFLIGHT_RETIRED")
    neg.assert_exact_main()
    candidate = candidate_proof(env, control.comment(env, REVIEW))
    with tempfile.TemporaryDirectory(prefix="qa-rotation-") as tmp:
        ca = Path(tmp) / "ca.pem"
        with os.fdopen(os.open(ca, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "wb") as handle:
            handle.write(env["QA_CA_CERT_PEM"].encode())
        evidence = collect({"PGDATABASE": env["QA_DATABASE_URL"], "PGSSLROOTCERT": str(ca)}, env, candidate)
    neg.assert_exact_main()
    candidate_proof(env, control.comment(env, REVIEW))
    state._write(Path(env["RUNNER_TEMP"]) / "qa-gemini-rotation-preflight.json", evidence)
    print("QA_GEMINI_ROTATION_READ_ONLY_PREFLIGHT_PASS")


if __name__ == "__main__":
    try:
        main()
    except neg.Denied as exc:
        print(f"QA_GEMINI_ROTATION_STOP:{exc}", flush=True)
        raise SystemExit(1) from None
    except Exception:
        print("QA_GEMINI_ROTATION_STOP:REDACTED_FAILURE", flush=True)
        raise SystemExit(1) from None
