"""Offline failure-boundary tests; no hosted connections or provider calls."""
import copy
import datetime as dt
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import MagicMock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "genie-qa"))
import negative_http_transport as neg
import parser_followup_contract as contract
import parser_followup_catalog as catalog
import parser_followup_upgrade as upgrade
import parser_function_versions as versions
import parser_smoke_lifecycle as lifecycle
import parser_smoke_transport as transport
import verify_followup_workflow as workflow_guard


class FollowupTests(unittest.TestCase):
    def env(self, apply=False):
        return {"GITHUB_ACTIONS": "true", "GITHUB_EVENT_NAME": "workflow_dispatch",
                "GITHUB_REPOSITORY": "oasisbaklawa2006/oasis-supabase-core",
                "GITHUB_REF": "refs/heads/main", "GITHUB_WORKFLOW_REF": upgrade.WORKFLOW,
                "GITHUB_SHA": "a" * 40, "GITHUB_WORKFLOW_SHA": "a" * 40,
                "EXPECTED_SHA": "a" * 40, "QA_APPROVED_PARSER_BUNDLE": versions.PIN,
                "QA_DATABASE_URL": "postgresql://postgres:synthetic@db.skhpmltfjgqitntkmclb.supabase.co:5432/postgres",
                "QA_FOLLOWUP_APPLY": "true" if apply else "false",
                "QA_AUTHORIZATION": contract.UPGRADE_AUTH if apply else "",
                "PRIOR_RUN": "123" if apply else "", "PRIOR_ARTIFACT": "456" if apply else "",
                "WINDOW_REFERENCE": "789" if apply else "", "QA_WINDOW_APPROVER": "dineshmutrejabackup-cmd"}

    def test_source_target_and_apply_authorization_fail_closed(self):
        for applying in (False, True):
            env = self.env(applying)
            upgrade.validate_context(env)
            variants = {"GITHUB_ACTIONS": "false", "GITHUB_EVENT_NAME": "push",
                        "GITHUB_REPOSITORY": "foreign/core", "GITHUB_REF": "refs/heads/candidate",
                        "GITHUB_WORKFLOW_REF": "foreign", "GITHUB_SHA": "b" * 40,
                        "GITHUB_WORKFLOW_SHA": "b" * 40, "EXPECTED_SHA": "b" * 40,
                        "QA_APPROVED_PARSER_BUNDLE": "foreign", "QA_FOLLOWUP_APPLY": "yes"}
            for field, value in variants.items():
                with self.subTest(field=field, applying=applying), self.assertRaises(neg.Denied):
                    upgrade.validate_context({**env, field: value})
            for dsn in (env["QA_DATABASE_URL"].replace("skhpmltfjgqitntkmclb", "tcxvcatsqqertcnycuop"),
                        env["QA_DATABASE_URL"] + "?options=-csearch_path=public"):
                with self.assertRaises(ValueError):
                    upgrade.validate_context({**env, "QA_DATABASE_URL": dsn})
        for field in ("QA_AUTHORIZATION", "PRIOR_RUN", "PRIOR_ARTIFACT", "WINDOW_REFERENCE"):
            with self.subTest(field=field), self.assertRaises(neg.Denied):
                upgrade.validate_context({**self.env(), field: "1"})
            with self.assertRaises(neg.Denied):
                upgrade.validate_context({**self.env(True), field: ""})

    def comment(self, env):
        body = ["QA-PARSER-EXCLUSIVE-WINDOW", "MAIN-MERGE-FREEZE",
                "QA-PARSER-ONE-FOLLOWUP-AUTHORITY-APPROVED",
                "release_sha=" + env["EXPECTED_SHA"], "preflight_run=" + env["PRIOR_RUN"],
                "preflight_artifact=" + env["PRIOR_ARTIFACT"], "legacy_run=" + contract.LEGACY_RUN,
                "legacy_sha256=" + contract.LEGACY_SHA, "followup_run=" + contract.FOLLOWUP_RUN,
                "expires_at=2026-12-06T01:00:00Z"]
        return {"body": "\n".join(body), "user": {"login": env["QA_WINDOW_APPROVER"]},
                "created_at": "2026-12-06T00:00:00Z", "updated_at": "2026-12-06T00:00:00Z"}

    def test_independent_review_binds_source_artifact_history_and_remaining_time(self):
        import parser_budget_upgrade as budget
        env = self.env(True)
        comment = self.comment(env)
        current = dt.datetime(2026, 12, 6, 0, 30, tzinfo=dt.timezone.utc)
        with patch.object(budget, "read_github_comment", return_value=comment) as read, patch.object(
                upgrade, "now", return_value=current):
            self.assertEqual(upgrade.verify_window(env, 900).hour, 1)
            read.assert_called_with(env, "789")
            for original in comment["body"].splitlines():
                broken = copy.deepcopy(comment)
                broken["body"] = broken["body"].replace(original, "")
                read.return_value = broken
                with self.subTest(missing=original), self.assertRaises(neg.Denied):
                    upgrade.verify_window(env, 900)
            for extra in ("release_sha=" + "b" * 40, "followup_run=" + contract.LEGACY_RUN,
                          "preflight_artifact=999", "expires_at=2026-12-06T01:00:00Z"):
                read.return_value = {**comment, "body": comment["body"] + "\n" + extra}
                with self.assertRaises(neg.Denied):
                    upgrade.verify_window(env, 900)
            for field, value in (("user", {"login": "oasisbaklawa2006"}),
                                 ("updated_at", "2026-12-06T00:01:00Z")):
                read.return_value = {**comment, field: value}
                with self.assertRaises(neg.Denied):
                    upgrade.verify_window(env, 900)
            for expiry in ("2026-12-06T02:00:00Z", "2026-12-06T00:31:00Z", "2026-02-30T01:00:00Z"):
                read.return_value = {**comment, "body": comment["body"].replace("2026-12-06T01:00:00Z", expiry)}
                with self.assertRaises(neg.Denied):
                    upgrade.verify_window(env, 900)

    def test_original_history_is_required_exactly_and_catalog_has_no_override(self):
        valid = {"count": 1, "run_id": contract.LEGACY_RUN, "mask": 31,
                 "expired": True, "sha": contract.LEGACY_SHA}
        contract.validate_history(valid)
        for field, value in (("count", 0), ("count", 2), ("run_id", contract.FOLLOWUP_RUN),
                             ("mask", 0), ("mask", 63), ("expired", False), ("sha", "f" * 64)):
            with self.subTest(field=field), self.assertRaises(neg.Denied):
                contract.validate_history({**valid, field: value})
        with self.assertRaises(neg.Denied):
            contract.validate_history({**valid, "unexpected": True})
        with patch.dict(os.environ, {"QA_FOLLOWUP_CATALOG_SHA": "f" * 64}):
            for phase in ("before", "after", "unknown"):
                with self.assertRaises(neg.Denied):
                    catalog.validate(b"unreviewed", phase)

    def test_sql_is_exact_literal_and_cannot_be_replaced_by_file_or_inputs(self):
        self.assertRegex(upgrade.source_sql(), r"^[0-9a-f]{64}$")
        root = neg.ROOT
        source = (root / "scripts/genie-qa/parser_followup_candidate.sql").read_bytes()
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "scripts/genie-qa/parser_followup_candidate.sql"
            path.parent.mkdir(parents=True)
            for changed in (source.replace(b"COMMIT;", b"ROLLBACK;"),
                            source.replace(b"CREATE TABLE", b"CREATE UNLOGGED TABLE"),
                            source.replace(contract.FOLLOWUP_RUN.encode(), contract.LEGACY_RUN.encode())):
                path.write_bytes(changed)
                with patch.object(neg, "ROOT", Path(tmp)), self.assertRaises(neg.Denied):
                    upgrade.source_sql()

    def test_preflight_never_enters_apply_and_failed_preflight_never_enters_apply(self):
        for applying in (False, True):
            with tempfile.TemporaryDirectory() as tmp:
                env = {**self.env(applying), "RUNNER_TEMP": tmp, "QA_CA_CERT_PEM": "synthetic CA"}
                with patch.dict(os.environ, env, clear=True), patch.object(neg, "assert_exact_main"), patch.object(
                        upgrade, "snapshot", return_value={"proof": "bounded"}), patch.object(upgrade, "apply") as apply:
                    if applying:
                        apply.return_value = {"proof": "bounded"}
                    upgrade.main()
                    self.assertEqual(apply.call_count, int(applying))
        with tempfile.TemporaryDirectory() as tmp, patch.dict(os.environ, {
                **self.env(True), "RUNNER_TEMP": tmp, "QA_CA_CERT_PEM": "synthetic CA"}, clear=True), patch.object(
                neg, "assert_exact_main"), patch.object(upgrade, "snapshot", side_effect=neg.Denied("drift")), patch.object(
                upgrade, "apply") as apply:
            with self.assertRaises(neg.Denied):
                upgrade.main()
            apply.assert_not_called()

    def test_changed_prior_or_missing_review_stops_before_database_connection(self):
        with patch.object(upgrade, "read_prior", return_value={"different": True}), patch.object(
                upgrade, "verify_window") as review:
            with self.assertRaisesRegex(neg.Denied, "PREFLIGHT_DRIFT"):
                upgrade.apply({}, {"RUNNER_TEMP": "/tmp"}, {})
            review.assert_not_called()
        with patch.object(upgrade, "read_prior", return_value={}), patch.object(
                upgrade, "verify_window", side_effect=neg.Denied("missing approval")):
            with self.assertRaisesRegex(neg.Denied, "missing approval"):
                upgrade.apply({}, {"RUNNER_TEMP": "/tmp"}, {})

    def test_post_ddl_catalog_failure_rolls_back_and_never_certifies(self):
        driver = MagicMock()
        conn = driver.connect.return_value
        cur = conn.cursor.return_value.__enter__.return_value
        cur.fetchone.side_effect = [("postgres", "off"), ({},), ("before",), ("after",)]
        cur.fetchall.return_value = [(contract.LEGACY_RUN,)]
        env = {**self.env(True), "RUNNER_TEMP": "/tmp"}
        with patch.dict(sys.modules, {"psycopg2": driver}), patch.dict(os.environ, {}, clear=True), patch.object(
                upgrade, "read_prior", return_value={}), patch.object(upgrade, "verify_window", return_value=
                dt.datetime(2099, 1, 1, tzinfo=dt.timezone.utc)), patch.object(neg, "assert_exact_main"), patch.object(
                contract, "validate_history"), patch.object(catalog, "validate", side_effect=[catalog.BEFORE_SHA,
                neg.Denied("catalog drift after DDL")]), patch.object(upgrade, "execute_ddl") as ddl, patch.object(
                upgrade, "snapshot") as post:
            with self.assertRaisesRegex(neg.Denied, "catalog drift"):
                upgrade.apply({"PGDATABASE": env["QA_DATABASE_URL"], "PGSSLROOTCERT": "/tmp/synthetic.pem"}, env, {})
            ddl.assert_called_once_with(cur)
            conn.commit.assert_not_called()
            conn.rollback.assert_called_once()
            conn.close.assert_called_once()
            post.assert_not_called()
            self.assertEqual(driver.connect.call_args.kwargs["sslmode"], "verify-full")

    @unittest.skipUnless(os.name == "posix", "runner no-follow checks require POSIX")
    def test_downloaded_prior_rejects_symlinks_special_files_and_oversize(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "preflight.json"
            path.write_text('{"safe":true}')
            self.assertEqual(upgrade.read_prior(path), {"safe": True})
            for data in ("[]", "", "x" * 32769):
                path.write_text(data)
                with self.assertRaises((neg.Denied, ValueError)):
                    upgrade.read_prior(path)
            path.unlink()
            target = Path(tmp) / "target"
            target.write_text("{}")
            path.symlink_to(target)
            with self.assertRaises(OSError):
                upgrade.read_prior(path)
            path.unlink()
            os.mkfifo(path)
            with self.assertRaises(neg.Denied):
                upgrade.read_prior(path)

    def test_followup_cannot_use_legacy_authorization_or_another_uuid(self):
        lifecycle.run_id({"QA_AUTHORIZATION": contract.AUTH, "QA_SMOKE_RUN_ID": contract.FOLLOWUP_RUN})
        for env in ({"QA_AUTHORIZATION": lifecycle.AUTH, "QA_SMOKE_RUN_ID": contract.FOLLOWUP_RUN},
                    {"QA_AUTHORIZATION": contract.AUTH, "QA_SMOKE_RUN_ID": contract.LEGACY_RUN}):
            with self.assertRaises(neg.Denied):
                lifecycle.run_id(env)
        with patch.object(neg, "db", return_value=b"[]") as query:
            for run, expected in ((contract.FOLLOWUP_RUN, contract.LEDGER), (contract.LEGACY_RUN, lifecycle.LEDGER)):
                with patch.dict(os.environ, {"QA_SMOKE_RUN_ID": run}):
                    self.assertEqual(lifecycle.ledger({}), [])
                    query.assert_called_with(expected, {})

    def test_transport_keeps_privileged_credentials_out_and_binds_new_uuid(self):
        env = {**self.env(), "GITHUB_WORKFLOW_REF": transport.WORKFLOW,
               "QA_AUTHORIZATION": contract.AUTH, "QA_SMOKE_RUN_ID": contract.FOLLOWUP_RUN,
               "GENIE_QA_SYNTHETIC_SMOKE_APPROVED": "true"}
        env.pop("QA_DATABASE_URL")
        transport.validate_context(env)
        for field in transport.PRIVILEGED:
            with self.subTest(field=field), self.assertRaises(neg.Denied):
                transport.validate_context({**env, field: "synthetic"})
        for fields in ({"QA_AUTHORIZATION": lifecycle.AUTH}, {"QA_SMOKE_RUN_ID": contract.LEGACY_RUN},
                       {"PGOPTIONS": "synthetic"}):
            with self.assertRaises(neg.Denied):
                transport.validate_context({**env, **fields})

    def test_parsed_workflow_rejects_unprotected_or_extra_write_routes(self):
        import yaml
        workflow = yaml.safe_load((neg.ROOT / ".github/workflows/genie-qa-parser-followup-authority.yml").read_text())
        workflow_guard.validate(workflow)
        job = workflow["jobs"]["followup-authority"]
        variants = []
        for field, value in (("environment", "production"), ("if", "always()"), ("continue-on-error", True),
                             ("permissions", {"contents": "write"}), ("env", {**job["env"], "QA_REF": "production"})):
            changed = copy.deepcopy(workflow)
            changed["jobs"]["followup-authority"][field] = value
            variants.append(changed)
        for index in range(len(job["steps"])):
            changed = copy.deepcopy(workflow)
            changed["jobs"]["followup-authority"]["steps"][index]["continue-on-error"] = True
            variants.append(changed)
        for index in (1, 7):
            changed = copy.deepcopy(workflow)
            changed["jobs"]["followup-authority"]["steps"][index]["run"] += "\necho unreviewed-command\n"
            variants.append(changed)
        changed = copy.deepcopy(workflow)
        changed[True]["push"] = {}
        variants.append(changed)
        changed = copy.deepcopy(workflow)
        changed[True]["workflow_dispatch"]["inputs"]["apply"]["default"] = True
        variants.append(changed)
        changed = copy.deepcopy(workflow)
        changed["jobs"]["followup-authority"]["steps"][7]["env"]["QA_DATABASE_URL"] = "${{ secrets.PRODUCTION_DB }}"
        variants.append(changed)
        changed = copy.deepcopy(workflow)
        changed["jobs"]["followup-authority"]["steps"][6], changed["jobs"]["followup-authority"]["steps"][7] = (
            changed["jobs"]["followup-authority"]["steps"][7], changed["jobs"]["followup-authority"]["steps"][6])
        variants.append(changed)
        for index, changed in enumerate(variants):
            with self.subTest(index=index), self.assertRaises((neg.Denied, KeyError)):
                workflow_guard.validate(changed)


if __name__ == "__main__":
    unittest.main()
