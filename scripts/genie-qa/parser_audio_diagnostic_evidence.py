"""Metadata-only verification of the encrypted artifact's native expiry."""
import os
import negative_http_transport as neg
import parser_audio_diagnostic_contract as c
import parser_audio_diagnostic_controls as control
import parser_audio_diagnostic_state as state


def main(env):
    control.context(env,cleanup=True)
    neg.require(env["QA_AUDIO_MODE"]=="diagnose","AUDIO_EVIDENCE_MODE_DENIED")
    run = control.github(env,"/repos/oasisbaklawa2006/oasis-supabase-core/actions/runs/"+env["GITHUB_RUN_ID"])
    neg.require(run.get("head_sha")==env["EXPECTED_SHA"] and run.get("path")==c.WORKFLOW_PATH
        and run.get("actor",{}).get("login")=="oasisbaklawa2006","AUDIO_EVIDENCE_RUN_INVALID")
    proof=control.retention(env,env["QA_AUDIO_OUTPUT_ARTIFACT"],"genie-qa-audio-encrypted-"+env["GITHUB_RUN_ID"])
    state.output(env,"qa-audio-artifact-retention.json",{**proof,"binding":c.binding(env["EXPECTED_SHA"],env["QA_AUDIO_RECIPIENT_SHA"])})
    print("QA_AUDIO_CIPHERTEXT_RETENTION_VERIFIED; owner decryption only",flush=True)


if __name__=="__main__":
    try:
        main(os.environ)
    except Exception:
        print("QA_AUDIO_EVIDENCE_STOP:owner_retention_reconciliation_required",flush=True)
        raise SystemExit(1) from None
