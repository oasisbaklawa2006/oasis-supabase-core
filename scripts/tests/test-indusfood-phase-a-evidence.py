#!/usr/bin/env python3
import importlib.util
import json
import tempfile
import unittest
from pathlib import Path

spec = importlib.util.spec_from_file_location("phase_a", Path(__file__).resolve().parents[1] / "check-indusfood-phase-a-evidence.py")
phase_a = importlib.util.module_from_spec(spec)
spec.loader.exec_module(phase_a)


class EvidenceTests(unittest.TestCase):
    def test_exact_ledger(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            before = {str(20260101000000 + n) for n in range(524)} | {"20261203090000"}
            after = before | phase_a.VERSIONS
            for suffix, values in (("before", before), ("after", after)):
                (root / f"production-migration-list-{suffix}.txt").write_text("\n".join(f"`{v}` | `{v}` | time" for v in sorted(values)))
            (root / "production-db-push-result.txt").write_text("\n".join(f"Applying migration {v}_test.sql..." for v in sorted(phase_a.VERSIONS)))
            records = [{"version": v} for v in sorted(phase_a.VERSIONS)]
            (root / "production-migration-applied-versions.json").write_text(json.dumps(records))
            (root / "production-migration-provenance.json").write_text(json.dumps({
                "status": "success", "workflow_run_id": phase_a.ORIGINAL_RUN, "workflow_run_attempt": "1",
                "core_commit_sha": phase_a.ORIGINAL_SHA, "production_project_ref": "tcxvcatsqqertcnycuop",
                "previous_production_max_version": "20261203090000", "new_production_max_version": "20261214074500",
                "applied_versions": records}))
            (root / "production-migration-ledger-report.txt").write_text(
                "Status: SUCCESS\nLocal migration count: 558\nRemote migration count: 544\n"
                "Remote-history reconciliation count: 35\nCanonical-lineage reconciliation count: 30\n"
                "Latest remote version: 20261214074500\nPending append-only versions:\nnone\n")
            (root / "indusfood-freeze-before.json").write_text(json.dumps({"releaseSha": phase_a.ORIGINAL_SHA, "updateRulesetIds": [29482455]}))
            self.assertEqual(phase_a.validate_ledger(root), after)
            (root / "production-migration-list-after.txt").write_text("\n".join(f"{v} | {v} | time" for v in sorted(after - {min(phase_a.VERSIONS)})))
            with self.assertRaises(ValueError):
                phase_a.validate_ledger(root)

    def rows(self, count, created="2026-06-14T16:59:52.323160Z", updated=None):
        return [{"id": f"id{n}", "name": f"object{n}", "metadata": {"size": n},
                 "created_at": created, "updated_at": updated or created} for n in range(count)]

    VERIFIED = {"rollout_flags": "verified", "product_media_bucket": "verified", "product_media_objects": "verified"}
    RESTRICTED = {k: "restricted_observer_catalog_only" for k in VERIFIED}

    def write(self, tmp, rows, checks=None):
        path = Path(tmp) / "objects.json"
        path.write_text(json.dumps({"checks": checks or self.VERIFIED, "inventory": rows}))
        return path

    def test_inventory_preserves_56_and_allows_additions(self):
        with tempfile.TemporaryDirectory() as tmp:
            result = phase_a.inventory(self.write(tmp, self.rows(56)))
            self.assertEqual((result["objectCount"], result["mode"]), (56, "full"))
            self.assertRegex(result["sha256"], r"^[0-9a-f]{64}$")
            extra = self.rows(56) + [{"id": "new", "name": "new", "metadata": {}, "created_at": "2026-12-15T01:00:00.000000Z",
                                      "updated_at": "2026-12-15T01:00:00.000000Z"}]
            self.assertEqual(phase_a.inventory(self.write(tmp, extra))["objectCount"], 57)

    def test_inventory_rejects_loss_duplicates_and_modification(self):
        with tempfile.TemporaryDirectory() as tmp:
            with self.assertRaises(ValueError):
                phase_a.inventory(self.write(tmp, self.rows(55)))
            dup = self.rows(56)
            dup[-1]["id"] = dup[0]["id"]
            with self.assertRaises(ValueError):
                phase_a.inventory(self.write(tmp, dup))
            modified = self.rows(56)
            modified[3]["updated_at"] = "2026-12-14T15:00:00.000000Z"
            with self.assertRaises(ValueError):
                phase_a.inventory(self.write(tmp, modified))
            with self.assertRaises(ValueError):
                phase_a.inventory(self.write(tmp, self.rows(57)))

    def test_inventory_digest_changes_with_content(self):
        with tempfile.TemporaryDirectory() as tmp:
            first = phase_a.inventory(self.write(tmp, self.rows(56)))["sha256"]
            changed = self.rows(56)
            changed[0]["metadata"] = {"size": 999}
            self.assertNotEqual(first, phase_a.inventory(self.write(tmp, changed))["sha256"])

    def test_restricted_observer_reports_catalog_only_never_verified(self):
        with tempfile.TemporaryDirectory() as tmp:
            result = phase_a.inventory(self.write(tmp, None, self.RESTRICTED))
            self.assertEqual((result["mode"], result["objectCount"], result["sha256"]), ("restricted_observer_catalog_only", None, None))
            # An inventory must not accompany an unreadable objects check, and unknown statuses are rejected.
            with self.assertRaises(ValueError):
                phase_a.inventory(self.write(tmp, self.rows(56), self.RESTRICTED))
            with self.assertRaises(ValueError):
                phase_a.inventory(self.write(tmp, None, {**self.RESTRICTED, "rollout_flags": "skipped"}))

    def certificate(self, tmp, **override):
        base = {"status": "PHASE_A_RECOVERY_CERTIFIED", "releaseSha": "a" * 40, "recoveryRunId": "7", "originalRunId": phase_a.ORIGINAL_RUN,
                "originalSha": phase_a.ORIGINAL_SHA, "originalArtifactId": phase_a.ORIGINAL_ARTIFACT,
                "originalArchiveSha256": phase_a.ORIGINAL_DIGEST, "projectRef": "tcxvcatsqqertcnycuop", "freezeRulesetId": 29482455,
                "counts": phase_a.EXPECTED_COUNTS, "latestVersion": "20261214074500", "pending": 0, "productionMutationPerformed": False,
                "schemaParity": True, "contractSmoke": True, "heldMutators": 18, "publicationHeld": True,
                "publicationPosture": "authenticated_only", "appliedVersions": sorted(phase_a.VERSIONS),
                "verificationMode": "full", "rowLevelChecks": self.VERIFIED, "preservedObjects": 56, "objectCount": 57,
                "postRunAdditions": 1, "inventorySha256": "b" * 64}
        base.update(override)
        path = Path(tmp) / "cert.json"
        path.write_text(json.dumps(base))
        return path

    def check_certificate(self, path):
        import subprocess, sys
        script = Path(__file__).resolve().parents[1] / "check-indusfood-phase-a-evidence.py"
        return subprocess.run([sys.executable, "-I", str(script), "certificate", str(path), "a" * 40, "7"], capture_output=True).returncode

    def test_certificate_full_and_restricted(self):
        with tempfile.TemporaryDirectory() as tmp:
            self.assertEqual(self.check_certificate(self.certificate(tmp)), 0)
            restricted = dict(verificationMode="restricted_observer_catalog_only", rowLevelChecks=self.RESTRICTED,
                              preservedObjects=None, objectCount=None, postRunAdditions=None, inventorySha256=None)
            self.assertEqual(self.check_certificate(self.certificate(tmp, **restricted)), 0)
            # Restricted checks must not carry object evidence, nor claim full mode.
            self.assertNotEqual(self.check_certificate(self.certificate(tmp, **{**restricted, "objectCount": 56})), 0)
            self.assertNotEqual(self.check_certificate(self.certificate(tmp, **{**restricted, "verificationMode": "full"})), 0)
            self.assertNotEqual(self.check_certificate(self.certificate(tmp, verificationMode="restricted_observer_catalog_only")), 0)
            self.assertNotEqual(self.check_certificate(self.certificate(tmp, heldMutators=17)), 0)

if __name__ == "__main__":
    unittest.main()
