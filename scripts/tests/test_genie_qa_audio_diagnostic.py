import base64
import contextlib
import copy
import datetime as dt
import io
import hashlib
import hmac
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import MagicMock,patch

from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric import rsa

sys.path.insert(0,str(Path(__file__).resolve().parents[1]/"genie-qa"))
import negative_http_transport as neg
import parser_audio_diagnostic_contract as c
import parser_audio_diagnostic_crypto as crypto
import parser_audio_diagnostic_controls as control
import parser_audio_diagnostic_lifecycle as life
import parser_audio_diagnostic_owner as owner
import parser_audio_diagnostic_state as state
import parser_audio_diagnostic_transport as transport
import parser_audio_diagnostic_recovery as recovery
import parser_smoke_state as private_io


class DiagnosticTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.key=rsa.generate_private_key(public_exponent=65537,key_size=3072)
        cls.pem=cls.key.public_key().public_bytes(serialization.Encoding.PEM,serialization.PublicFormat.SubjectPublicKeyInfo).decode()
        _,cls.recipient=crypto.public_key(cls.pem)
        cls.binding=c.binding("a"*40,cls.recipient)

    def env(self,mode="preflight"):
        return {"GITHUB_ACTIONS":"true","GITHUB_EVENT_NAME":"workflow_dispatch",
            "GITHUB_REPOSITORY":"oasisbaklawa2006/oasis-supabase-core","GITHUB_REF":"refs/heads/main",
            "GITHUB_WORKFLOW_REF":c.WORKFLOW,"GITHUB_SHA":"a"*40,"GITHUB_WORKFLOW_SHA":"a"*40,
            "GITHUB_ACTOR":"oasisbaklawa2006","GITHUB_TRIGGERING_ACTOR":"oasisbaklawa2006",
            "GITHUB_RUN_ATTEMPT":"1","GITHUB_RUN_ID":"987","EXPECTED_SHA":"a"*40,
            "QA_AUDIO_MODE":mode,"QA_AUTHORIZATION":c.AUTH if mode=="diagnose" else "",
            "QA_AUDIO_REVIEW":"123" if mode=="diagnose" else "",
            "PRIOR_RUN":"456" if mode=="diagnose" else "","PRIOR_ARTIFACT":"789" if mode=="diagnose" else "",
            "QA_AUDIO_PROVIDER_REVIEW":"432","QA_WINDOW_APPROVER":"dineshmutrejabackup-cmd",
            "QA_SMOKE_RUN_ID":c.RUN,"QA_APPROVED_AUDIO_PARSER_BUNDLE":c.PIN,
            "QA_AUDIO_RECIPIENT_PEM":self.pem,"QA_AUDIO_RECIPIENT_SHA":self.recipient}

    def test_encrypted_roundtrip_preserves_exact_synthetic_result_without_plaintext(self):
        body={"ok":True,"lines":[{"productName":"PRIVATE-SYNTHETIC-OBSERVATION","quantity":9,"uom":"kilograms"}],"unrelated":"not retained"}
        record=transport.capture_record(body,self.binding)
        self.assertFalse(record["oracle_matches"])
        self.assertNotIn("unrelated",record)
        envelope=crypto.seal(record,self.pem,self.binding)
        self.assertNotIn("PRIVATE-SYNTHETIC-OBSERVATION",json.dumps(envelope))
        self.assertEqual(crypto.unseal(envelope,self.key,self.binding),record)
        second=crypto.seal(record,self.pem,self.binding)
        for field in ("nonce","wrapped_key","ciphertext"):
            self.assertNotEqual(second[field],envelope[field])

    def test_ciphertext_nonce_wrapped_key_binding_and_wrong_key_are_rejected(self):
        envelope=crypto.seal({"bounded":"synthetic"},self.pem,self.binding)
        for field in ("ciphertext","nonce","wrapped_key"):
            tampered=copy.deepcopy(envelope)
            raw=bytearray(base64.b64decode(tampered[field]))
            raw[0]^=1
            tampered[field]=base64.b64encode(raw).decode()
            with self.subTest(field=field),self.assertRaises(Exception):
                crypto.unseal(tampered,self.key,self.binding)
        for field in self.binding:
            changed={**self.binding,field:"changed"}
            with self.subTest(field=field),self.assertRaises(neg.Denied):
                crypto.unseal(envelope,self.key,changed)
        wrong=rsa.generate_private_key(public_exponent=65537,key_size=3072)
        with self.assertRaises(neg.Denied):
            crypto.unseal(envelope,wrong,self.binding)

    def test_public_key_size_recipient_and_capture_limits_fail_closed(self):
        weak=rsa.generate_private_key(public_exponent=65537,key_size=2048)
        weak_pem=weak.public_key().public_bytes(serialization.Encoding.PEM,serialization.PublicFormat.SubjectPublicKeyInfo).decode()
        for value in (weak_pem,"-----BEGIN PRIVATE KEY-----","not a key"):
            with self.assertRaises((neg.Denied,ValueError)):
                crypto.public_key(value)
        with self.assertRaisesRegex(neg.Denied,"RECIPIENT_DRIFT"):
            crypto.seal({},self.pem,{**self.binding,"recipient_sha256":"f"*64})
        with self.assertRaisesRegex(neg.Denied,"CAPTURE_TOO_LARGE"):
            crypto.seal({"data":"x"*16384},self.pem,self.binding)

    def test_valid_mismatch_is_diagnostic_success_and_invalid_schema_is_rejected(self):
        valid={"ok":True,"lines":[{"productName":"Synthetic Genie Cashew","quantity":9,"uom":"kg"}]}
        self.assertTrue(transport.capture_record(valid,self.binding)["oracle_matches"])
        for field,value in (("quantity",True),("quantity",float("nan")),("productName",""),("productName","x"*181),("uom","x"*41)):
            changed=copy.deepcopy(valid)
            changed["lines"][0][field]=value
            with self.subTest(field=field),self.assertRaises(neg.Denied):
                transport.capture_record(changed,self.binding)
        with self.assertRaises(neg.Denied):
            transport.capture_record({"ok":True,"lines":[{**valid["lines"][0],"extra":"forbidden"}]},self.binding)

    def test_main_source_actor_run_attempt_pin_and_write_mode_are_fixed(self):
        control.context(self.env())
        control.context(self.env("diagnose"))
        for key,value in (("GITHUB_ACTIONS","false"),("GITHUB_ACTOR","dineshmutrejabackup-cmd"),
                ("GITHUB_TRIGGERING_ACTOR","other"),("GITHUB_REF","refs/heads/candidate"),
                ("GITHUB_WORKFLOW_REF","foreign"),("GITHUB_SHA","b"*40),("GITHUB_RUN_ATTEMPT","2"),
                ("QA_SMOKE_RUN_ID",c.old.FOLLOWUP_RUN),("QA_APPROVED_AUDIO_PARSER_BUNDLE","foreign"),
                ("QA_AUDIO_RECIPIENT_SHA","f"*64)):
            with self.subTest(key=key),self.assertRaises(neg.Denied):
                control.context({**self.env(),key:value})
        for key in ("QA_AUTHORIZATION","QA_AUDIO_REVIEW","PRIOR_RUN","PRIOR_ARTIFACT"):
            with self.assertRaises(neg.Denied):
                control.context({**self.env(),key:"123"})
            with self.assertRaises(neg.Denied):
                control.context({**self.env("diagnose"),key:""})

    def test_transport_rejects_every_privileged_credential_and_ambient_pg_setting(self):
        env=self.env("diagnose")
        transport.context(env)
        for key in (*transport.shared.PRIVILEGED,"PGHOST"):
            with self.subTest(key=key),self.assertRaises(neg.Denied):
                transport.context({**env,key:"synthetic"})
        for key,value in (("QA_SMOKE_RUN_ID",c.old.FOLLOWUP_RUN),("QA_AUTHORIZATION",c.CLEANUP),("GITHUB_RUN_ATTEMPT","2")):
            with self.assertRaises(neg.Denied):
                transport.context({**env,key:value})

    def test_owner_operations_are_denied_on_ci_or_noninteractive_channels(self):
        for env in ({"GITHUB_ACTIONS":"true"},{"CI":"1"},{}):
            with patch.dict(os.environ,env,clear=True),patch.object(sys.stdin,"isatty",return_value=False):
                with self.assertRaises(ValueError):
                    owner.local_owner()

    def test_source_sql_and_accepted_contract_are_pinned_without_overrides(self):
        # The historical run never accepts the new parser source.
        with self.assertRaisesRegex(neg.Denied, "AUDIO_PARSER_SOURCE_CHANGED"):
            c.source_sql()
        sql=c.candidate_sql()
        self.assertIn("CREATE TABLE genie_qa_parser_budget.audio_diagnostic",sql)
        self.assertNotIn("BEGIN;",sql)
        self.assertNotIn("COMMIT;",sql)
        self.assertNotIn("DELETE FROM",sql)
        self.assertNotIn("UPDATE genie_qa_parser_budget.run_window",sql)
        self.assertNotIn("UPDATE genie_qa_parser_budget.followup_window",sql)

    def test_exact_function_metadata_allows_only_the_two_recorded_recycles(self):
        for count in (0,1,2):
            rows={slug:dict(zip(c.FIELDS,(identity,slug,version+count,"ACTIVE",jwt,digest)))
                for slug,(identity,version,jwt,digest) in c.START.items()}
            self.assertEqual(len(c.functions(rows,count)),4)
            for field,value in (("version",True),("verify_jwt",1),("id","foreign"),("ezbr_sha256","f"*64)):
                changed=copy.deepcopy(rows)
                changed["ai-order-parse"][field]=value
                with self.assertRaises(neg.Denied):
                    c.functions(changed,count)
        for invalid in (-1,3,True,"1"):
            with self.assertRaises(neg.Denied):
                c.functions({},invalid)

    def test_read_only_preflight_never_connects_a_writer_or_provisions(self):
        with tempfile.TemporaryDirectory() as tmp:
            env={**self.env(),"RUNNER_TEMP":tmp,"QA_AUDIO_PHASE":"prepare","QA_AUDIO_RETENTION_ARTIFACT":"111",
                 "QA_DATABASE_URL":"postgresql://postgres:synthetic@db.skhpmltfjgqitntkmclb.supabase.co:5432/postgres",
                 "QA_CA_CERT_PEM":"synthetic","QA_SYNTHETIC_FIXTURE_DIR":tmp}
            with patch.dict(os.environ,env,clear=True),patch.object(control,"acceptance"),patch.object(
                    control,"retention"),patch.object(c,"source_sql"),patch.object(c.fixture,"inspect_approved_fixture"),patch.object(neg,"assert_exact_main"),patch.object(
                    life,"snapshot",return_value={"bounded":"proof"}),patch.object(life,"prepare") as prepare,patch.object(
                    life,"connect") as connect,contextlib.redirect_stdout(io.StringIO()):
                life.main()
                prepare.assert_not_called()
                connect.assert_not_called()
                self.assertEqual(json.loads((Path(tmp)/"preflight.json").read_text()),{"bounded":"proof"})

    def test_resume_requires_exact_installed_catalog_and_empty_slot(self):
        raw=b"reviewed installed catalog\n"
        read=MagicMock(return_value=[])
        with patch.object(c,"FRESH",True),patch.object(c,"AFTER_CATALOG",hashlib.sha256(raw).hexdigest()):
            self.assertTrue(life.resume_ready(raw,read))
            read.assert_called_once_with()
            read.return_value=[{"reserved":False}]
            with self.assertRaisesRegex(neg.Denied,"AUDIO_AUTHORITY_ALREADY_USED"):
                life.resume_ready(raw,read)
            with self.assertRaisesRegex(neg.Denied,"AUDIO_CATALOG_DRIFT"):
                life.resume_ready(b"drift",read)

    def test_resume_checks_history_without_reinstalling_authority(self):
        conn=MagicMock()
        cur=conn.cursor.return_value.__enter__.return_value
        cur.fetchone.side_effect=[("reviewed",),([],),([],)]
        with patch.object(c,"FRESH",True),patch.object(life,"connect",return_value=conn),patch.object(
                life,"resume_ready",side_effect=lambda raw, read: read()==[]),patch.object(
                life,"transaction_checks"),patch.object(neg,"assert_exact_main"),patch.object(
                control,"execution",return_value=dt.datetime(2099,1,1,tzinfo=dt.timezone.utc)),patch.object(
                life,"histories") as live_history,patch.object(life,"verify_followup_histories") as spent_history,patch.object(
                c,"source_sql") as ddl,patch.object(c,"catalog"),patch.object(neg,"db",return_value=b"[]"):
            life.apply_authority({},self.env("diagnose"))
            conn.commit.assert_called_once()
            live_history.assert_called_once_with({})
            self.assertTrue(callable(spent_history.call_args.args[0]))
            ddl.assert_not_called()

    def test_transaction_readback_failure_rolls_back_before_any_identity_or_provider(self):
        conn=MagicMock()
        with patch.object(life,"resume_ready",return_value=False),patch.object(life,"connect",return_value=conn),patch.object(life,"transaction_checks",side_effect=[None,neg.Denied("drift")]),patch.object(
                control,"execution",return_value=dt.datetime(2099,1,1,tzinfo=dt.timezone.utc)),patch.object(neg,"assert_exact_main"),patch.object(c,"source_sql",side_effect=c.candidate_sql):
            with self.assertRaisesRegex(neg.Denied,"drift"):
                life.apply_authority({},self.env("diagnose"))
            conn.commit.assert_not_called()
            conn.rollback.assert_called_once()
            conn.close.assert_called_once()

    def test_history_rejects_any_refund_reset_changed_identity_or_unexpired_window(self):
        valid={"legacy":{"count":1,"run_id":c.old.LEGACY_RUN,"mask":31,"expired":True,"sha":c.old.LEGACY_SHA},
               "followup":{"count":1,"run_id":c.old.FOLLOWUP_RUN,"mask":31,"expired":True,
                    "sha":"b247f51aab6a0795921d59c296881e6e9fc1384e394584bd628f331c5f8a266f"}}
        c.history(valid)
        for section in valid:
            for key,value in (("count",0),("count",True),("mask",0),("mask",63),("expired",False),("sha","f"*64),("run_id",c.RUN)):
                changed=copy.deepcopy(valid)
                changed[section][key]=value
                with self.subTest(section=section,key=key),self.assertRaises(neg.Denied):
                    c.history(changed)

    @unittest.skipUnless(os.name=="posix","runner ownership proof requires POSIX")
    def test_malformed_session_does_not_block_digest_revocation_or_identity_cleanup(self):
        with tempfile.TemporaryDirectory() as tmp:
            env={**self.env("diagnose"),"RUNNER_TEMP":tmp,"QA_AUDIO_PROBE_OUTCOME":"failure"}
            path=state.directory(env)
            private_io.create(path)
            state.write(path,"intent.json",{**self.binding,"held_sha256":c.HELD_INVENTORY_SHA})
            state.write(path,"session.json",{"malformed":"no credentials"})
            state.write(path,"revocation.json",{"run_id":c.RUN})
            with patch.dict(os.environ,env,clear=True),patch.object(life,"revoke") as revoke,patch.object(
                    life.shared,"cleanup") as cleanup,patch.object(life.shared,"service_key",return_value="synthetic"),patch.object(
                    neg,"public_key",return_value="synthetic"),patch.object(life,"histories"),patch.object(life,"recycles",return_value=2),patch.object(
                    life,"held",return_value={}),patch.object(life.shared,"inventory_digest",return_value=c.HELD_INVENTORY_SHA),patch.object(
                    c,"catalog"),patch.object(neg,"db"),patch.object(neg,"assert_exact_main"):
                with self.assertRaisesRegex(neg.Denied,"AUDIO_SESSION_DRIFT"):
                    life.finalize({},env)
                revoke.assert_called_once()
                cleanup.assert_called_once()
                self.assertFalse(path.exists())

    @unittest.skipUnless(os.name=="posix","runner ownership proof requires POSIX")
    def test_state_cannot_follow_symlinks_or_read_foreign_mode(self):
        with tempfile.TemporaryDirectory() as tmp:
            path=state.directory({"RUNNER_TEMP":tmp})
            private_io.create(path)
            state.write(path,"session.json",{"safe":True})
            (path/"session.json").chmod(0o644)
            with self.assertRaises(neg.Denied):
                state.read(path,"session.json")
            (path/"session.json").unlink()
            (path/"session.json").symlink_to(Path(tmp)/"missing")
            with self.assertRaises(OSError):
                state.read(path,"session.json")

    def review(self,body):
        return {"user":{"login":"dineshmutrejabackup-cmd"},"created_at":"2030-01-01T00:00:00Z",
                "updated_at":"2030-01-01T00:00:00Z","body":"\n".join(body)}

    def provider_review(self,env):
        project,nonce=c.PROVIDER_PROJECT,"b"*64
        proof=hmac.new(bytes.fromhex(env["QA_GEMINI_APPROVED_DIGEST"]),c.provider_proof_message(project,nonce),hashlib.sha256).hexdigest()
        return self.review(["QA-AUDIO-PROVIDER-CUSTODY-REVIEWED","credential_tag="+c.TAG,
            "provider_project="+project,"billing_mode=free-tier-billing-disabled","provider_cap_inr=0",
            "key_project_binding=reviewed","cap_enforcement=reviewed","provider_retention_reviewed=true",
            "proof_reference=https://aistudio.google.com/api-keys?project="+project,
            "key_project_binding_nonce="+nonce,"key_project_binding_proof="+proof])

    def test_provider_review_proves_key_pairing_and_rejects_alerts_wrong_project_or_stale_evidence(self):
        env={**self.env(),"QA_GEMINI_APPROVED_DIGEST":hashlib.sha256(b"offline-only-key").hexdigest()}
        review=self.provider_review(env)
        now=dt.datetime(2030,1,1,0,10,tzinfo=dt.timezone.utc)
        with patch.object(control.budget,"read_github_comment",return_value=review) as read,patch.object(control,"now",return_value=now):
            facts=control.custody(env)
            self.assertEqual(facts["provider_cap_inr"],"0")
            for old,new in (("provider_cap_inr=0","provider_cap_inr=100"),
                    ("free-tier-billing-disabled","spend-alert"),(c.PROVIDER_PROJECT,"different-project-456"),
                    ("key_project_binding=reviewed","key_project_binding=unknown"),
                    ("https://aistudio.google.com/api-keys","https://untrusted.invalid/api-keys")):
                read.return_value={**review,"body":review["body"].replace(old,new)}
                with self.subTest(change=old),self.assertRaises(neg.Denied):
                    control.custody(env)
            read.return_value={**review,"updated_at":"2030-01-01T00:01:00Z"}
            with self.assertRaises(neg.Denied):
                control.custody(env)
            read.return_value=review
            with patch.object(control,"now",return_value=now+dt.timedelta(days=2)),self.assertRaises(neg.Denied):
                control.custody(env)

    def test_fresh_execution_requires_every_contract_artifact_privacy_and_spend_binding(self):
        env=self.env("diagnose")
        facts={"provider_project":"qa-provider-project-123","billing_mode":"free-tier-billing-disabled","provider_cap_inr":"0"}
        required=["QA-PARSER-EXCLUSIVE-WINDOW","MAIN-MERGE-FREEZE","QA-AUDIO-ONE-CASE-DIAGNOSTIC-APPROVED",
            "contract_sha256="+c.SHA,"contract_acceptance="+c.ACCEPTANCE,"release_sha="+env["EXPECTED_SHA"],
            "preflight_run=456","preflight_artifact=789","diagnostic_run_id="+c.RUN,"request_sha256="+c.fixture.REQUEST_SHA,
            "recipient_sha256="+self.recipient,"provider_review_comment=432","provider_project="+facts["provider_project"],
            "provider_cap_inr=0","upstream_attempt_limit=3","parser_invocation_limit=1","capture=owner-encrypted",
            "retention_hours=24","recipient_test_decryption=reviewed","synthetic_only=true","gemini_only=true",
            "provider_retention_reviewed=true","provider_controls_frozen=true","expires_at=2030-01-01T00:59:00Z"]
        review=self.review(required)
        now=dt.datetime(2030,1,1,0,10,tzinfo=dt.timezone.utc)
        with patch.object(control,"custody",return_value=facts),patch.object(control,"comment",return_value=review) as read,patch.object(control,"now",return_value=now):
            self.assertEqual(control.execution(env,1800).minute,59)
            for line in required:
                read.return_value=self.review([part for part in required if part!=line])
                with self.subTest(missing=line),self.assertRaises(neg.Denied):
                    control.execution(env,1800)
            for extra in ("release_sha="+"b"*40,"parser_invocation_limit=2","recipient_sha256="+"f"*64):
                read.return_value=self.review([*required,extra])
                with self.assertRaises(neg.Denied):
                    control.execution(env,1800)
            read.return_value=review
            with patch.object(control,"now",return_value=now+dt.timedelta(minutes=30)),self.assertRaises(neg.Denied):
                control.execution(env,1800)

    def test_retention_and_foreign_artifact_provenance_fail_closed_before_capture(self):
        env=self.env()
        value={"id":111,"expired":False,"workflow_run":{"id":987},"name":"proof","size_in_bytes":123,
               "created_at":"2030-01-01T00:00:00Z","expires_at":"2030-01-02T00:00:00Z"}
        now=dt.datetime(2030,1,1,0,10,tzinfo=dt.timezone.utc)
        with patch.object(control,"github",return_value=value) as read,patch.object(control,"now",return_value=now):
            self.assertEqual(control.retention(env,"111","proof")["retention_hours"],24)
            for key,new in (("expired",True),("workflow_run",{"id":999}),("name","foreign"),
                           ("size_in_bytes",70000),("expires_at","2030-01-02T00:01:00Z")):
                read.return_value={**value,key:new}
                with self.subTest(field=key),self.assertRaises(neg.Denied):
                    control.retention(env,"111","proof")

    @unittest.skipUnless(os.name=="posix","runner handoff requires POSIX")
    def test_single_request_encrypts_mismatch_then_finalizes_without_exposing_the_name(self):
        raw=b"offline mocked audio bytes"
        request=transport.smoke.request_bytes(transport.smoke.media_request("order.wav","audio","audio/wav",raw))
        request_sha=hashlib.sha256(request).hexdigest()
        with tempfile.TemporaryDirectory() as tmp,patch.object(c.fixture,"REQUEST_SHA",request_sha):
            env={**self.env("diagnose"),"RUNNER_TEMP":tmp,"QA_PUBLISHABLE_KEY":"sb_publishable_offline",
                "QA_SYNTHETIC_FIXTURE_DIR":tmp,"QA_AUDIO_PROBE_OUTCOME":"success"}
            binding=c.binding(env["EXPECTED_SHA"],self.recipient)
            path=state.directory(env)
            private_io.create(path)
            session={**binding,"uid":"00000000-0000-4000-8000-000000000002","token":"a.b.c","expires_at":"2030-01-01T00:29:00Z"}
            state.write(path,"session.json",session)
            state.write(path,"active.json",{**binding,"expires_at":session["expires_at"]})
            state.write(path,"intent.json",{**binding,"held_sha256":c.HELD_INVENTORY_SHA})
            state.write(path,"revocation.json",{"run_id":c.RUN})
            body={"ok":True,"lines":[{"productName":"PRIVATE-OBSERVED-PRODUCT","quantity":9,"uom":"kg"}]}
            output=io.StringIO()
            with patch.object(c.fixture,"inspect_approved_fixture"),patch.object(c.fixture,"read_bounded",return_value=raw),patch.object(
                    control,"now",return_value=dt.datetime(2030,1,1,0,10,tzinfo=dt.timezone.utc)),patch.object(
                    neg,"http",return_value=(200,body)) as http,contextlib.redirect_stdout(output):
                transport.run(env)
                with self.assertRaises(FileExistsError):
                    transport.run(env)
                http.assert_called_once()
            self.assertNotIn("PRIVATE-OBSERVED-PRODUCT",output.getvalue())
            envelope=json.loads((Path(tmp)/"qa-audio-result.enc.json").read_text())
            self.assertEqual(crypto.unseal(envelope,self.key,binding)["lines"],body["lines"])
            self.assertNotIn("PRIVATE-OBSERVED-PRODUCT",json.dumps(envelope))
            rows=[{"run_id":c.RUN,"reserved":True,"buyer":session["uid"],"company":c.COMPANY,
                   "github_run_id":987,"request_sha":request_sha}]
            with patch.dict(os.environ,env,clear=True),patch.object(life,"revoke") as revoke,patch.object(life.shared,"cleanup") as cleanup,patch.object(
                    life.shared,"service_key",return_value="synthetic"),patch.object(neg,"public_key",return_value="synthetic"),patch.object(
                    life,"histories"),patch.object(life,"recycles",return_value=2),patch.object(life,"held",return_value={}),patch.object(
                    life.shared,"inventory_digest",return_value=c.HELD_INVENTORY_SHA),patch.object(c,"catalog"),patch.object(
                    neg,"db",side_effect=[b"catalog",json.dumps(rows).encode()]),patch.object(neg,"assert_exact_main"),contextlib.redirect_stdout(output):
                life.finalize({},env)
                revoke.assert_called_once()
                cleanup.assert_called_once()
            final=json.loads((Path(tmp)/"qa-audio-final.json").read_text())
            self.assertFalse(final["oracle_matches"])
            self.assertNotIn("PRIVATE-OBSERVED-PRODUCT",json.dumps(final))
            self.assertFalse(path.exists())

    def test_parsed_workflow_keeps_ciphertext_retention_unprivileged_transport_and_unconditional_cleanup(self):
        import yaml
        import verify_audio_diagnostic_workflow as guard
        root=Path(__file__).resolve().parents[2]
        workflow=yaml.safe_load((root/c.WORKFLOW_PATH).read_text())
        guard.validate(workflow)
        variants=[]
        for key,value in (("environment","production"),("if","always()"),("continue-on-error",True)):
            changed=copy.deepcopy(workflow)
            changed["jobs"]["diagnostic"][key]=value
            variants.append(changed)
        for i in range(21):
            changed=copy.deepcopy(workflow)
            changed["jobs"]["diagnostic"]["steps"][i]["continue-on-error"]=True
            variants.append(changed)
        for i,field,value in ((15,"env",{"GH_TOKEN":"forbidden"}),(16,"if","inputs.mode == 'diagnose'"),
                             (17,"with",{"path":"plaintext.json","retention-days":30}),
                             (1,"run","echo bypass")):
            changed=copy.deepcopy(workflow)
            changed["jobs"]["diagnostic"]["steps"][i][field]=value
            variants.append(changed)
        for changed in variants:
            with self.assertRaises((neg.Denied,KeyError)):
                guard.validate(changed)

    def test_owner_pairing_proof_reveals_neither_provider_key_nor_its_digest(self):
        value=base64.urlsafe_b64encode(os.urandom(32)).decode().rstrip("=")
        project="qa-provider-project-123"
        output=io.StringIO()
        with patch.object(owner,"local_owner"),patch.object(owner.getpass,"getpass",return_value=value),contextlib.redirect_stdout(output):
            owner.prove_provider(project)
        text=output.getvalue()
        self.assertNotIn(value,text)
        self.assertNotIn(hashlib.sha256(value.encode()).hexdigest(),text)
        fields=dict(line.split("=",1) for line in text.splitlines() if "=" in line)
        expected=hmac.new(hashlib.sha256(value.encode()).digest(),
            c.provider_proof_message(project,fields["key_project_binding_nonce"]),hashlib.sha256).hexdigest()
        self.assertEqual(fields["key_project_binding_proof"],expected)

    def test_recovery_cannot_be_used_as_preflight_or_diagnostic_execution(self):
        env={**self.env("recover"),"QA_AUTHORIZATION":c.CLEANUP,"QA_AUDIO_REVIEW":"123","RECOVERY_RUN":"456"}
        control.context(env,cleanup=True)
        with self.assertRaises(neg.Denied):
            control.context(env)
        with self.assertRaises(neg.Denied):
            control.context(self.env(),cleanup=True)
        with self.assertRaises(neg.Denied):
            control.context({**env,"QA_AUTHORIZATION":c.AUTH},cleanup=True)

    @unittest.skipUnless(os.name=="posix","runner ownership proof requires POSIX")
    def test_expired_run_recovery_only_revokes_and_cleans_and_refuses_foreign_or_live_rows(self):
        now=dt.datetime(2030,1,1,0,10,tzinfo=dt.timezone.utc)
        original={"status":"completed","path":c.WORKFLOW_PATH,"display_title":"QA audio diagnose",
            "head_branch":"main","event":"workflow_dispatch","actor":{"login":"oasisbaklawa2006"},"head_sha":"b"*40}
        row={"run_id":c.RUN,"github_run_id":456,"buyer":"00000000-0000-4000-8000-000000000002",
            "company":c.COMPANY,"request_sha":c.fixture.REQUEST_SHA,"expires_at":"2030-01-01T00:00:00+00:00"}
        review=self.review(["QA-PARSER-EXCLUSIVE-WINDOW","QA-AUDIO-DIAGNOSTIC-CLEANUP-APPROVED",
            "release_sha="+"a"*40,"original_release_sha="+"b"*40,"original_run=456",
            "diagnostic_run_id="+c.RUN,"revocation_artifact=none","expires_at=2030-01-01T00:59:00Z"])
        inventory={slug:dict(zip(c.FIELDS,(identity,slug,version+2,"ACTIVE",jwt,digest)))
            for slug,(identity,version,jwt,digest) in c.START.items()}
        with tempfile.TemporaryDirectory() as tmp:
            env={**self.env("recover"),"RUNNER_TEMP":tmp,"QA_AUTHORIZATION":c.CLEANUP,"QA_AUDIO_REVIEW":"123","RECOVERY_RUN":"456"}
            with patch.dict(os.environ,env,clear=True),patch.object(control,"github",return_value=original),patch.object(
                    control,"comment",return_value=review),patch.object(control,"now",return_value=now),patch.object(
                    neg,"db",side_effect=[b"true",json.dumps([row]).encode()]),patch.object(life,"revoke") as revoke,patch.object(
                    shared_mock:=recovery.shared,"cleanup") as cleanup,patch.object(shared_mock,"service_key",return_value="synthetic"),patch.object(
                    neg,"public_key",return_value="synthetic"),patch.object(life,"histories"),patch.object(life,"secret_map",return_value={}),patch.object(
                    shared_mock,"inventory_digest",return_value=c.HELD_INVENTORY_SHA),patch.object(neg,"function_inventory",return_value=inventory),patch.object(
                    neg,"http") as http,patch.object(life,"connect") as connect,contextlib.redirect_stdout(io.StringIO()):
                recovery.execute({},env)
                revoke.assert_called_once()
                cleanup.assert_called_once()
                http.assert_not_called()
                connect.assert_not_called()
                self.assertFalse(state.directory(env).exists())
            for changed in ({**row,"github_run_id":999},{**row,"expires_at":"2030-01-01T01:00:00+00:00"}):
                with patch.object(control,"github",return_value=original),patch.object(control,"comment",return_value=review),patch.object(
                        control,"now",return_value=now),patch.object(neg,"db",side_effect=[b"true",json.dumps([changed]).encode()]),patch.object(life,"revoke") as revoke:
                    with self.assertRaisesRegex(neg.Denied,"EXPIRED_OWN_ROW"):
                        recovery.execute({},env)
                    revoke.assert_not_called()


    def test_policy_uses_only_one_real_buyer_and_rejects_assigned_nil_sentinel(self):
        buyer="00000000-0000-4000-8000-000000000002"
        values=c.access_binding(buyer,"2030-01-01T00:19:00Z")
        self.assertEqual(json.loads(values["GENIE_QA_PARSER_ACCESS"])["users"],[buyer,c.POLICY_SENTINEL])
        self.assertEqual(values["GENIE_QA_SMOKE_RUN_ID"],c.RUN)
        with self.assertRaises(neg.Denied):
            c.access_binding(c.POLICY_SENTINEL,"2030-01-01T00:19:00Z")
        with patch.object(neg,"db",return_value=b"false"):
            life.sentinel_absent({})
        with patch.object(neg,"db",return_value=b"true"),self.assertRaisesRegex(neg.Denied,"SENTINEL_ASSIGNED"):
            life.sentinel_absent({})

    @unittest.skipUnless(os.name=="posix","runner state requires POSIX")
    def test_revocation_removes_only_owned_settings_even_when_credential_drift_prevents_acceptance(self):
        values=c.access_binding("00000000-0000-4000-8000-000000000002","2030-01-01T00:19:00Z")
        digests=life.shared.value_digests(values)
        rows=[{"name":name,"value":digest} for name,digest in digests.items()]+[{"name":"GEMINI_API_KEY","value":"e"*64}]
        with tempfile.TemporaryDirectory() as tmp:
            env={**self.env("diagnose"),"RUNNER_TEMP":tmp}
            path=state.directory(env)
            private_io.create(path)
            state.write(path,"revocation.json",{"run_id":c.RUN,"release_sha":env["EXPECTED_SHA"],"digests":digests})
            with patch.object(neg,"management",side_effect=[rows,rows[-1:]]),patch.object(life,"mutate") as mutate,patch.object(
                    life.inv,"approved_credential",side_effect=neg.Denied("credential drift")) as credential:
                life.revoke(path,env)
                mutate.assert_called_once_with("DELETE",list(life.shared.NAMES),path)
                credential.assert_not_called()
            with patch.object(neg,"management",return_value=rows[-1:]),patch.object(life.inv,"approved_credential",side_effect=neg.Denied("credential drift")):
                with self.assertRaises(neg.Denied):
                    life.secret_map()
            for changed in ({**digests,life.shared.NAMES[0]:"f"*64},):
                foreign=[{"name":name,"value":digest} for name,digest in changed.items()]
                with patch.object(neg,"management",return_value=foreign),patch.object(life,"mutate") as mutate:
                    with self.assertRaisesRegex(neg.Denied,"FOREIGN_ACCESS"):
                        life.revoke(path,env)
                    mutate.assert_not_called()

    def test_every_step_is_bounded_and_diagnose_budget_fits_full_cleanup(self):
        import yaml
        root=Path(__file__).resolve().parents[2]
        workflow=yaml.safe_load((root/c.WORKFLOW_PATH).read_text())
        job=workflow["jobs"]["diagnostic"]
        # Worst case includes every diagnosis prefix, activation, probe, full
        # 600s + kill-grace finalizer, and post-cleanup artifact verification.
        diagnosis=[0,1,2,3,4,5,7,8,9,10,11,13,14,15,16,17,18,19]
        minutes=sum(job["steps"][i]["timeout-minutes"] for i in diagnosis)
        self.assertGreater(job["timeout-minutes"],minutes)
        self.assertGreaterEqual(job["steps"][16]["timeout-minutes"]*60,660)
        self.assertNotIn("runner.temp",json.dumps(job["env"]))


if __name__=="__main__":
    unittest.main()
