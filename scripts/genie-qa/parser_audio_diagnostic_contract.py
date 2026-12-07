"""Fixed accepted diagnostic scope. No live authority is granted by constants."""
import hashlib
import json
import os
from pathlib import Path

from negative_http_transport import require
import parser_followup_catalog as old_catalog
import parser_followup_contract as old
import parser_audio_fixture_audit as fixture

RUN = "f1c90625-0153-4e59-a896-5d3cc2a5112d"
SHA = "b418a71386ea6e27c2f612581428ca9ccf02d45d0faf7736c4f515e991006abc"
ACCEPTANCE = "7445456857"
AUTH = "AUTHORIZE-GENIE-QA-AUDIO-ONE-CASE-DIAGNOSTIC"
CLEANUP = "AUTHORIZE-GENIE-QA-AUDIO-DIAGNOSTIC-CLEANUP"
WORKFLOW_PATH = ".github/workflows/genie-qa-parser-audio-diagnostic.yml"
WORKFLOW = "oasisbaklawa2006/oasis-supabase-core/" + WORKFLOW_PATH + "@refs/heads/main"
PIN = "06a7ce0c-6c54-4198-a915-021d63549a2f:9:87e9df117c7f65172f7a4e484fdc2e9820981b9e35233bb96e1e80556b8a4e1e"
FRESH_RUN = "cb9d670c-aedd-4bb7-a90c-6350fb5d8d06"
FRESH_PIN = "06a7ce0c-6c54-4198-a915-021d63549a2f:14:9f763fdcd26506534211c7be6b09940a67a63531ceb883006091c4fdb964e6e1"
V19_RUN = "babc9a40-4fe5-4582-b7b7-5193f3cc5abf"
V19_PIN = "06a7ce0c-6c54-4198-a915-021d63549a2f:19:c218b9fd075252e03835093e87ec0830de0a3ab7c5e2f8b6f4a9e9581bec107a"
V19 = os.environ.get("QA_AUDIO_V19") == "true"
FRESH = V19 or os.environ.get("QA_AUDIO_FRESH_WAV") == "true"
if FRESH:
    RUN, PIN = (V19_RUN, V19_PIN) if V19 else (FRESH_RUN, FRESH_PIN)
FIELDS = ("id","slug","version","status","verify_jwt","ezbr_sha256")
START = {
    "msg91-otp":("a48a673d-5a68-4e58-8448-2373d02876d2",27,False,"47b2b980f89ec5a813dc72e5c4de29128dfb1b4a457ee56d57a3eed3cd5c034f"),
    "buyer-login-gateway":("6937a49a-6d0d-4186-8455-a1bdaabe2f4b",19,False,"ebb2a2615f9045e2a71b9a9a0c9e1cba7e503523da1812643e7791e1b3dc0398"),
    "msg91-session-bridge":("7840aa95-5038-4369-a053-6f27648c4998",25,False,"47c64fb7996548e59301cff7bfe2886a9e06a3bb41b0ff168676abfd8c0d5ee3"),
    "ai-order-parse":("06a7ce0c-6c54-4198-a915-021d63549a2f",9,True,"87e9df117c7f65172f7a4e484fdc2e9820981b9e35233bb96e1e80556b8a4e1e"),
}
# Exact post-replacement pins from protected preflight 47654880086, artifact 15990226408.
TAG = "a0ecc05715b45238cac52066374349b709203a5ab5212ffedd963596f6626f3f"
PROVIDER_PROJECT = "gen-lang-client-0476206640"
PROVIDER_REFERENCE = "Core#495:QA-PARSER-APPROVED:7454572538"
HELD_INVENTORY_SHA = "f309b0735135377468dd1f54f11992cd469ff32ede483bc1fb2a2e46ec092788"
POLICY_SENTINEL = "00000000-0000-0000-0000-000000000000"
POLICY_SENTINEL_EXISTS = "SELECT EXISTS(SELECT 1 FROM auth.users WHERE id='00000000-0000-0000-0000-000000000000'::uuid)::text"
COMPANY = "a6150000-0000-4000-8000-000000000001"
BEFORE_CATALOG = old_catalog.AFTER_SHA
AFTER_CATALOG = "969887f08ba7fdcae014af34f1bf819d633f1bd5bb01aab774c8f1d25f4368b4"
SQL_SHA = "7f938f3ba1283eca8d6ad51411020f719852395270f718d8290def96db7ab760"
HISTORY = """SELECT jsonb_build_object('legacy',
(SELECT jsonb_build_object('count',count(*),'run_id',min(run_id::text),'mask',min(reserved_mask),
'expired',bool_and(expires_at<clock_timestamp()),
'sha',min(encode(sha256(convert_to(to_jsonb(w)::text||chr(10),'UTF8')),'hex')))
FROM genie_qa_parser_budget.run_window w),
'followup',(SELECT jsonb_build_object('count',count(*),'run_id',min(run_id::text),
'mask',min(reserved_mask),'expired',bool_and(expires_at<clock_timestamp()),
'sha',min(encode(sha256(convert_to(to_jsonb(w)::text||chr(10),'UTF8')),'hex')))
FROM genie_qa_parser_budget.followup_window w))"""
LEDGER = "SELECT coalesce(jsonb_agg(to_jsonb(w)),'[]'::jsonb) FROM genie_qa_parser_budget.audio_diagnostic w"


if FRESH:
    START = {slug: (identity, version + 4, jwt, digest)
             for slug, (identity, version, jwt, digest) in START.items()}
    START["ai-order-parse"] = ("06a7ce0c-6c54-4198-a915-021d63549a2f", 14, True,
                               "9f763fdcd26506534211c7be6b09940a67a63531ceb883006091c4fdb964e6e1")
    BEFORE_CATALOG = "ec5346086bf3a2ed4b9dc1c37d997a5ff51d38c8c5e1bd4961f88a496406c3f2"
    AFTER_CATALOG = "364c2535e83ffbbb4894f7ed0240a153c29498610c44cdc0ff38e636554dff1e"
    SQL_SHA = "03658f3dbbf04628f4ea6c0f94377027962a19569d6f57d3505972fcc090e3d5"
    LEDGER = "SELECT coalesce(jsonb_agg(to_jsonb(w)),'[]'::jsonb) FROM genie_qa_parser_budget.audio_final_diagnostic w"


if V19:
    START = {slug: (identity, version + 4, jwt, digest)
             for slug, (identity, version, jwt, digest) in START.items()}
    START["ai-order-parse"] = ("06a7ce0c-6c54-4198-a915-021d63549a2f", 19, True, V19_PIN.rsplit(":", 1)[1])
    BEFORE_CATALOG = "92b6559d23304dd9093b70e475eb0f71babd5fe9c0da1439fae55b248223d6ea"
    AFTER_CATALOG = "9053268af4ed2c0dc6b2019dbfd8e9c757e8cda3c61677d0d824413056e951bb"
    SQL_SHA = "912c6b03e2d1989a542962a21263f545db46dc0bf684524b3612ca2935d3b2e4"
    LEDGER = "SELECT coalesce(jsonb_agg(to_jsonb(w)),'[]'::jsonb) FROM genie_qa_parser_budget.audio_v19_diagnostic w"


def history(value):
    require(isinstance(value, dict) and set(value) == {"legacy", "followup"}, "AUDIO_HISTORY_INVALID")
    require(all(isinstance(value[name],dict) and type(value[name].get("count")) is int
                and type(value[name].get("mask")) is int and type(value[name].get("expired")) is bool
                for name in ("legacy","followup")),"AUDIO_HISTORY_INVALID")
    old.validate_history(value["legacy"])
    require(value["followup"] == {"count": 1, "run_id": old.FOLLOWUP_RUN, "mask": 31,
            "expired": True, "sha": "b247f51aab6a0795921d59c296881e6e9fc1384e394584bd628f331c5f8a266f"},
            "AUDIO_FOLLOWUP_HISTORY_DRIFT")


def functions(rows, count):
    require(type(count) is int and count in (0, 1, 2), "AUDIO_RECYCLE_INVALID")
    require(isinstance(rows, dict) and set(rows) == set(START), "AUDIO_FUNCTION_SET_DRIFT")
    result = []
    for slug, (identity, version, jwt, digest) in sorted(START.items()):
        expected = dict(zip(FIELDS, (identity, slug, version + count, "ACTIVE", jwt, digest)))
        row = rows[slug]
        require(isinstance(row,dict) and type(row.get("version")) is int and type(row.get("verify_jwt")) is bool
                and {k: row.get(k) for k in FIELDS} == expected, "AUDIO_FUNCTION_DRIFT:" + slug)
        result.append(expected)
    return result


def catalog(raw, after=False):
    expected = AFTER_CATALOG if after else BEFORE_CATALOG
    require(hashlib.sha256(raw).hexdigest() == expected, "AUDIO_CATALOG_DRIFT")
    return expected


SOURCE_FILES = {'supabase/functions/ai-order-parse/index.ts': '2f452fbd4adf1dbf14fc277aa8cda7194bf34d661ad1e032dd54237a0f03650f', 'supabase/functions/_shared/genieOrderParse.ts': '1f7816b112e94040c50c4c7cb9318c66e9357708fb0ccfc34ab5035e6be0099f', 'supabase/functions/_shared/geminiProvider.ts': '7b25473ef06b225592c1192685d39e64264c8b8b7f31f54ca6ab1cedcb9cfe90', 'supabase/functions/_shared/integrationRetryContract.ts': '6a73f0f0bf0476c157e39d64747e8240ac58ba0793d7c643c51e708a45b7b533'}


def source_sql():
    root = Path(__file__).resolve().parents[2]
    source = dict(SOURCE_FILES)
    if FRESH:
        source["supabase/functions/ai-order-parse/index.ts"] = "af7750c5c8d61cd7f68d487ec45a7c607b3a9125eed6feeb8c7f68a0951e96d4"
        source["supabase/functions/_shared/geminiProvider.ts"] = "78e8b59fcf0e1894ffafca0fbbe1a5a34f66ad9fe6f0ec94a1aac2ab99a7dd2d"
    if V19:
        source["supabase/functions/ai-order-parse/index.ts"] = "c21a3ca6d0ae4f9ed169a9f6edd945043184126402163f1a4e6ab2a657577d2a"
        source["supabase/functions/_shared/genieOrderParse.ts"] = "b196f963f4914e5db41e3bbfd211e88ce8ba151c9dc5a560fcf9abc75c4346a0"
    require(all(hashlib.sha256((root/name).read_text(encoding="utf-8").encode()).hexdigest()==digest for name,digest in source.items()), "AUDIO_PARSER_SOURCE_CHANGED")
    if FRESH:
        filename = "parser_audio_v19_candidate.sql" if V19 else "parser_audio_final_candidate.sql"
        raw = (root / "scripts/genie-qa" / filename).read_bytes()
        require(hashlib.sha256(raw).hexdigest() == SQL_SHA
                and raw.startswith(b"BEGIN;\n") and raw.endswith(b"COMMIT;\n"), "AUDIO_FRESH_SQL_DRIFT")
        return raw.decode().removeprefix("BEGIN;\n").removesuffix("COMMIT;\n")
    return candidate_sql()


def candidate_sql():
    """Check the original SQL and contract independently for disposable DB tests."""
    root = Path(__file__).resolve().parents[2]
    accepted = (root / "docs/runbooks/GENIE_QA_AUDIO_DIAGNOSTIC_CONTRACT.md").read_bytes()
    require(hashlib.sha256(accepted).hexdigest() == SHA, "AUDIO_ACCEPTED_CONTRACT_DRIFT")
    raw = (root / "scripts/genie-qa/parser_audio_diagnostic_candidate.sql").read_bytes()
    require(hashlib.sha256(raw).hexdigest() == SQL_SHA and raw.startswith(b"BEGIN;\n")
            and raw.endswith(b"COMMIT;\n"), "AUDIO_SQL_SOURCE_DRIFT")
    return raw.decode().removeprefix("BEGIN;\n").removesuffix("COMMIT;\n")


def binding(release, recipient):
    return {"contract_sha256": SHA, "release_sha": release, "run_id": RUN,
            "request_sha256": fixture.REQUEST_SHA, "recipient_sha256": recipient}


def canonical(value):
    return json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=True, allow_nan=False).encode()


def provider_proof_message(project,nonce):
    return ("CORE495-AUDIO-PROVIDER-PAIRING|"+SHA+"|"+project+"|"+nonce).encode()


def access_binding(buyer, expires):
    # The pinned parser policy requires two UUIDs. Nil is not provisioned and
    # must be absent from Auth; the reservation RPC still admits only buyer.
    import re
    require(isinstance(buyer,str) and re.fullmatch(r"[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}",buyer)
            and buyer!=POLICY_SENTINEL,"AUDIO_BUYER_INVALID")
    return {"GENIE_QA_PARSER_ACCESS":json.dumps({"users":[buyer,POLICY_SENTINEL],"expires_at":expires},
                sort_keys=True,separators=(",",":")),"GENIE_QA_SMOKE_RUN_ID":RUN}
