import datetime as dt
import hashlib
import hmac
import json
from pathlib import Path
import sys
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "genie-qa"))
import parser_gemini_rotation_preflight as rotation


class RotationTests(unittest.TestCase):
    def test_candidate_pairing_requires_current_independent_proof_and_exact_scope(self):
        digest = hashlib.sha256(b"offline fake candidate").hexdigest()
        nonce = "a" * 64
        proof = hmac.digest(bytes.fromhex(digest), rotation.audio.provider_proof_message(rotation.PROJECT, nonce), "sha256").hex()
        approval = {
            "created_at": "2026-12-06T08:42:16Z",
            "body": "\n".join((
                "QA-GEMINI-FREE-TIER-ROTATION-SOURCE-APPROVED",
                "review_sha256=" + rotation.REVIEW_SHA,
                "baseline_sha=" + rotation.BASE,
                "qa_project=" + rotation.neg.REF,
                "provider_project=" + rotation.PROJECT,
                "key_project_binding=reviewed",
                "provider_retention_reviewed=true",
                "proof_reference=https://aistudio.google.com/u/1/projects",
                "billing_mode=free-tier-billing-disabled",
                "provider_cap_inr=0",
                "scope=source-only",
                "provider_requests_authorized_now=0",
                "key_project_binding_nonce=" + nonce,
                "key_project_binding_proof=" + proof,
            )),
        }
        now = dt.datetime(2026, 12, 6, 9, tzinfo=dt.timezone.utc)
        with patch.object(rotation.control, "now", return_value=now):
            self.assertEqual(rotation.candidate_proof({"QA_CANDIDATE_DIGEST": digest}, approval), digest)
            with self.assertRaisesRegex(rotation.neg.Denied, "PAIRING_MISMATCH"):
                rotation.candidate_proof({"QA_CANDIDATE_DIGEST": "d" * 64}, approval)
            for line in ("provider_cap_inr=100", "scope=write", "provider_requests_authorized_now=1"):
                with self.assertRaises(rotation.neg.Denied):
                    rotation.candidate_proof({"QA_CANDIDATE_DIGEST": digest}, {**approval, "body": approval["body"] + "\n" + line})
        with patch.object(rotation.control, "now", return_value=now + dt.timedelta(hours=24)):
            with self.assertRaisesRegex(rotation.neg.Denied, "REVIEW_STALE"):
                rotation.candidate_proof({"QA_CANDIDATE_DIGEST": digest}, approval)

    def test_candidate_substitution_matches_existing_tag_algorithm_and_preserves_input(self):
        current = {"GEMINI_API_KEY": "a" * 64, "OTHER": "b" * 64}
        candidate, tag_key = "c" * 64, "d" * 64
        aggregate, tag = rotation.proposed_inventory(current, candidate, tag_key)
        updated = {**current, "GEMINI_API_KEY": candidate}
        self.assertEqual(aggregate, rotation.smoke.inventory_digest(updated))
        self.assertEqual(current["GEMINI_API_KEY"], "a" * 64)
        with patch.dict(rotation.os.environ, {
            "QA_GEMINI_APPROVAL_REFERENCE": rotation.APPROVAL,
            "APPROVAL_REFERENCE": rotation.APPROVAL,
            "QA_GEMINI_APPROVED_DIGEST": candidate,
            "QA_CREDENTIAL_TAG_KEY": tag_key,
        }):
            import parser_release_inventory as inv
            rows = [{"name": k, "value": v} for k, v in updated.items()]
            self.assertEqual(inv.approved_credential(rows)[1], tag)
        self.assertNotIn(candidate, json.dumps([aggregate, tag]))
        for invalid, key in ((current["GEMINI_API_KEY"], tag_key), (candidate, candidate)):
            with self.assertRaises(rotation.neg.Denied):
                rotation.proposed_inventory(current, invalid, key)

    def test_foreign_actor_attempt_or_source_is_denied(self):
        repo, sha = "oasisbaklawa2006/oasis-supabase-core", "f" * 40
        ctx = {
            "GITHUB_ACTIONS": "true", "GITHUB_EVENT_NAME": "workflow_dispatch",
            "GITHUB_REPOSITORY": repo, "GITHUB_REF": "refs/heads/main",
            "GITHUB_ACTOR": "oasisbaklawa2006", "GITHUB_TRIGGERING_ACTOR": "oasisbaklawa2006",
            "GITHUB_RUN_ATTEMPT": "1", "EXPECTED_SHA": sha, "GITHUB_SHA": sha, "GITHUB_WORKFLOW_SHA": sha,
            "GITHUB_WORKFLOW_REF": f"{repo}/{rotation.WORKFLOW}@refs/heads/main",
        }
        rotation.context(ctx)
        for name, value in (("GITHUB_ACTOR", "other"), ("GITHUB_RUN_ATTEMPT", "2"), ("GITHUB_WORKFLOW_SHA", rotation.BASE)):
            with self.assertRaises(rotation.neg.Denied):
                rotation.context({**ctx, name: value})


if __name__ == "__main__":
    unittest.main()
