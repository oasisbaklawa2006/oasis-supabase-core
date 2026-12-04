import os
import sys
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "genie-qa"))
import parser_release_inventory as inv
import parser_authenticated_smoke as smoke
from negative_http_transport import Denied


class ParserReleaseTests(unittest.TestCase):
    def test_secret_inventory_fail_closed(self):
        inv.validate_secret_names([{"name": "GEMINI_API_KEY"}])
        for rows in ([], [{"name": "GEMINI_API_KEY"}, {"name": "OPENAI_API_KEY"}],
                     [{"name": "GEMINI_API_KEY"}, {"name": "GEMINI_API_KEY"}]):
            with self.assertRaises(Denied):
                inv.validate_secret_names(rows)

    def test_exact_functions_and_first_deploy(self):
        rows = {slug: {"slug": slug, "version": version, "ezbr_sha256": digest,
                       "status": "ACTIVE", "verify_jwt": False}
                for slug, (version, digest) in inv.BUNDLES.items()}
        reference = "Core#495:QA-PARSER-APPROVED:123"
        digest = "b" * 64
        env = {"QA_GEMINI_APPROVAL_REFERENCE": reference, "APPROVAL_REFERENCE": reference,
               "QA_GEMINI_APPROVED_DIGEST": digest}
        with patch.dict(os.environ, env), patch.object(inv, "management", return_value=[{"name": "GEMINI_API_KEY", "digest": digest}]), patch.object(inv, "function_inventory", return_value=rows):
            evidence = inv.snapshot("before")
            self.assertEqual(len(evidence["functions"]), 3)
            self.assertEqual(set(evidence), {"project_ref", "credential_approval", "functions"})
            self.assertEqual(evidence["credential_approval"], reference)
            self.assertNotIn(digest, str(evidence))
            rows["ai-order-parse"] = {"slug": "ai-order-parse", "version": 1,
                                      "status": "ACTIVE", "verify_jwt": True,
                                      "ezbr_sha256": "a" * 64}
            self.assertEqual(len(inv.snapshot("after")["functions"]), 4)
            with self.assertRaises(Denied):
                inv.snapshot("before")
            rows["ai-order-parse"]["verify_jwt"] = False
            with self.assertRaises(Denied):
                inv.snapshot("after")

    def test_credential_binding_rejects_rotation(self):
        reference = "Core#495:QA-PARSER-APPROVED:123"
        env = {"QA_GEMINI_APPROVAL_REFERENCE": reference, "APPROVAL_REFERENCE": reference,
               "QA_GEMINI_APPROVED_DIGEST": "a" * 64}
        with patch.dict(os.environ, env):
            with self.assertRaises(Denied):
                inv.approved_credential([{"name": "GEMINI_API_KEY", "digest": "b" * 64}])

    def test_observe_retains_failed_parser_metadata(self):
        with patch.object(inv, "function_inventory", return_value={"ai-order-parse": {
            "id": "a" * 36, "slug": "ai-order-parse", "status": "INACTIVE",
            "version": 1, "verify_jwt": False, "ezbr_sha256": "b" * 64
        }}):
            observed = inv.observed_parser()
            self.assertTrue(observed["parser_present"])
            self.assertFalse(observed["parser"]["verify_jwt"])

    def test_response_rejects_invalid_and_invented_lines(self):
        line = {"productName": "Synthetic Genie Cashew", "quantity": 9, "uom": "kg"}
        smoke.verify_response(200, {"ok": True, "lines": [line]}, 200, smoke.EXPECTED, "text")
        for value in (True, "9", float("nan"), -9, 10):
            with self.assertRaises(Denied):
                smoke.verify_response(200, {"ok": True, "lines": [dict(line, quantity=value)]},
                                      200, smoke.EXPECTED, "text")
        with self.assertRaises(Denied):
            smoke.verify_response(401, {"ok": True, "lines": [line]}, 401, None, "deny")

    def test_release_artifact_and_shared_dependency_guards(self):
        root = Path(__file__).resolve().parents[2]
        release = (root / ".github/workflows/genie-qa-parser-release.yml").read_text(encoding="utf-8")
        offline = (root / ".github/workflows/genie-qa-parser-offline.yml").read_text(encoding="utf-8")
        self.assertIn("path: reviewed-preflight\n          merge-multiple: true", release)
        self.assertIn("name: Record sanitized deployment evidence\n        if: always() && inputs.deploy == true", release)
        for dependency in ("negative_http_transport.py", "verify_qa_target.py", "forward_preservation.sql"):
            self.assertIn("scripts/genie-qa/" + dependency, offline)

    def test_distinct_company_scope(self):
        with patch.object(smoke, "identity", side_effect=[("a", "company"), ("b", "company"), ("c", None)]):
            with self.assertRaises(Denied):
                smoke.verify_identities("public", ("a", "b", "c"))


if __name__ == "__main__":
    unittest.main()
