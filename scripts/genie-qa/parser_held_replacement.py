"""Exact held QA v11 replacement and negative-gate evidence binding."""
import hashlib
import json
import os
from pathlib import Path
import re
import sys

import negative_http_transport as neg
import parser_audio_diagnostic_contract as previous
import parser_release_inventory as release

SLUG = "ai-order-parse"
BASE_PARSER = previous.START[SLUG]
NEXT_VERSION = 12
V19_DEPLOYMENT_RUN = "47817615114"
V19_DEPLOYMENT_SHA = "f9eaa650f83957e72189baa03fa379f559ca5e69"
V19_BUNDLE = "c218b9fd075252e03835093e87ec0830de0a3ab7c5e2f8b6f4a9e9581bec107a"
V19_CATALOG = "9053268af4ed2c0dc6b2019dbfd8e9c757e8cda3c61677d0d824413056e951bb"
V19_DIAGNOSTIC_LEDGER = """SELECT coalesce(jsonb_agg(to_jsonb(w)),'[]'::jsonb)
FROM genie_qa_parser_budget.audio_v19_diagnostic w"""
V16_CLOSURE = "f9fcfef4d3955228477e0cb4f7de91fe40cfcd89b346283fa349f4139dc85e46"
V16_CATALOG = "364c2535e83ffbbb4894f7ed0240a153c29498610c44cdc0ff38e636554dff1e"
V16_BUNDLE = "9f763fdcd26506534211c7be6b09940a67a63531ceb883006091c4fdb964e6e1"
V16_SPENT_WAV_SHA = "1635cdc87e4bb579dd4f5844804aa6bc65cf448136d8aa67339e30e62db75683"
V16_SPENT_WAV = """SELECT jsonb_build_object('count',count(*),
'expired',bool_and(expires_at<clock_timestamp()),'reserved',bool_and(reserved),
'sha',min(encode(sha256(convert_to(to_jsonb(w)::text||chr(10),'UTF8')),'hex')))
FROM genie_qa_parser_budget.audio_final_diagnostic w"""
PRIOR_FINAL_LEDGER = """SELECT coalesce(jsonb_agg(to_jsonb(w)),'[]'::jsonb)
FROM genie_qa_parser_budget.final_smoke_window w"""
CANDIDATE_CLOSURE = "355781bbefccdedee90357f83c2bacec6768ac3c72197d8a5a02198508ae0a37"
OLD_CLOSURE = "7d7192af09943587141855644a85d5ed19d220cc2ebedcc900b1b952f36975ae"
DIAGNOSTIC_ROW_SHA = "8ba997b87729a79a39ffff679cddf3407154f714d044af25dfc9ede4e9710b72"
DIAGNOSTIC_HISTORY = """SELECT jsonb_build_object('count',count(*),
'expired',bool_and(expires_at<clock_timestamp()),'reserved',bool_and(reserved),
'sha',min(encode(sha256(convert_to(to_jsonb(w)::text||chr(10),'UTF8')),'hex')))
FROM genie_qa_parser_budget.audio_diagnostic w"""


def held_secrets(entries):
    release.validate_secret_names(entries)
    values = {row["name"]: row.get("value") for row in entries}
    neg.require(not {"GENIE_QA_PARSER_ACCESS", "GENIE_QA_SMOKE_RUN_ID"} & values.keys()
                and all(isinstance(value, str) and re.fullmatch(r"[0-9a-f]{64}", value)
                        for value in values.values()),
                "QA_REPLACEMENT_MUST_BE_HELD")
    neg.require(hashlib.sha256(previous.canonical(values)).hexdigest()
                == previous.HELD_INVENTORY_SHA, "QA_REPLACEMENT_SECRET_DRIFT")


def v16_selected():
    return os.environ.get("QA_REPLACEMENT_V16") == "true"


def v16_inventory(rows, *, after, bundle_sha=None):
    neg.require(isinstance(rows, dict) and rows.keys() == previous.START.keys(),
                "QA_REPLACEMENT_FUNCTION_SET_DRIFT")
    expected = {slug: (identity, version + 6, jwt, digest)
                for slug, (identity, version, jwt, digest) in previous.START.items()}
    parser = rows[SLUG]
    neg.require(isinstance(parser, dict), "QA_REPLACEMENT_PARSER_MISSING")
    digest = parser.get("ezbr_sha256") if after else V16_BUNDLE
    neg.require(isinstance(digest, str) and re.fullmatch(r"[0-9a-f]{64}", digest)
                and (not after or digest != V16_BUNDLE)
                and (bundle_sha is None or digest == bundle_sha), "QA_V16_REPLACEMENT_BUNDLE_DRIFT")
    expected[SLUG] = (BASE_PARSER[0], 17 if after else 16, True, digest)
    result = []
    for slug, (identity, version, jwt, sha) in sorted(expected.items()):
        record = dict(zip(previous.FIELDS, (identity, slug, version, "ACTIVE", jwt, sha)))
        row = rows[slug]
        neg.require(isinstance(row, dict) and type(row.get("version")) is int
                    and type(row.get("verify_jwt")) is bool
                    and {field: row.get(field) for field in previous.FIELDS} == record,
                    "QA_V16_FUNCTION_DRIFT:" + slug)
        result.append(record)
    return result


def v19_inventory(rows, recycles=0):
    neg.require(type(recycles) is int and recycles in (0, 1, 2),
                "QA_V19_RECYCLE_INVALID")
    neg.require(all(isinstance(row, dict) and type(row.get("version")) is int
                    for row in rows.values()), "QA_V19_FUNCTION_VERSION_INVALID")
    offset = 2 + recycles
    base = {slug: {**row, "version": row["version"] - offset} for slug, row in rows.items()}
    return [{**row, "version": row["version"] + offset}
            for row in v16_inventory(base, after=True, bundle_sha=V19_BUNDLE)]


def v19_selected():
    return os.environ.get("QA_REPLACEMENT_V19") == "true"


def replacement_inventory(rows, *, after, bundle_sha=None):
    if v19_selected():
        neg.require(after and bundle_sha == V19_BUNDLE, "QA_V19_REPLACEMENT_BINDING_INVALID")
        return v19_inventory(rows)
    if v16_selected():
        return v16_inventory(rows, after=after, bundle_sha=bundle_sha)
    """Require exactly one version change on the existing parser identity."""
    if not after:
        return previous.functions(rows, 2)
    neg.require(isinstance(rows, dict) and rows.keys() == previous.START.keys(),
                "QA_REPLACEMENT_FUNCTION_SET_DRIFT")
    parser = rows[SLUG]
    neg.require(isinstance(parser, dict), "QA_REPLACEMENT_PARSER_MISSING")
    identity, _, jwt, old_digest = BASE_PARSER
    digest = parser.get("ezbr_sha256")
    neg.require(isinstance(digest, str) and re.fullmatch(r"[0-9a-f]{64}", digest)
                and digest != old_digest and (bundle_sha is None or digest == bundle_sha),
                "QA_REPLACEMENT_BUNDLE_DRIFT")
    neg.require(type(parser.get("version")) is int and
                {field: parser.get(field) for field in previous.FIELDS}
                == dict(zip(previous.FIELDS, (identity, SLUG, NEXT_VERSION, "ACTIVE", jwt, digest)))
                and parser.get("verify_jwt") is True, "QA_REPLACEMENT_IDENTITY_DRIFT")
    normalized = {**rows, SLUG: {**parser, "version": NEXT_VERSION - 1,
                                 "ezbr_sha256": old_digest}}
    return [
        {**row, "version": NEXT_VERSION, "ezbr_sha256": digest} if row["slug"] == SLUG else row
        for row in previous.functions(normalized, 2)
    ]


def snapshot(phase):
    entries = neg.management("secrets")
    held_secrets(entries)
    approval, tag = release.approved_credential(entries)
    neg.require((approval, tag) == (previous.PROVIDER_REFERENCE, previous.TAG),
                "QA_REPLACEMENT_CREDENTIAL_DRIFT")
    return {"project_ref": neg.REF, "credential_approval": approval, "credential_tag": tag,
            "functions": replacement_inventory(neg.function_inventory(), after=phase == "after")}


def histories(read):
    previous.history(json.loads(read(previous.HISTORY)))
    history = json.loads(read(DIAGNOSTIC_HISTORY))
    neg.require(history == {"count": 1, "expired": True, "reserved": True, "sha": DIAGNOSTIC_ROW_SHA},
                "QA_REPLACEMENT_DIAGNOSTIC_HISTORY_DRIFT")


def v16_histories(read):
    histories(read)
    neg.require(json.loads(read(V16_SPENT_WAV)) ==
                {"count": 1, "expired": True, "reserved": True, "sha": V16_SPENT_WAV_SHA},
                "QA_V16_SPENT_WAV_HISTORY_DRIFT")
    neg.require(json.loads(read(PRIOR_FINAL_LEDGER)) == [], "QA_V16_PRIOR_SMOKE_WINDOW_PRESENT")


def v16_preservation(read):
    import parser_followup_catalog as census

    v16_histories(read)
    digest = hashlib.sha256(read(census.CATALOG)).hexdigest()
    neg.require(digest == V16_CATALOG, "QA_V16_CATALOG_DRIFT")
    return {"catalog_sha256": digest, "diagnostic_history_sha256": DIAGNOSTIC_ROW_SHA,
            "spent_wav_history_sha256": V16_SPENT_WAV_SHA}


def v19_histories(read):
    from parser_final_smoke import V17_LEDGER

    v16_histories(read)
    neg.require(json.loads(read(V17_LEDGER)) == [], "QA_V19_PRIOR_SMOKE_WINDOW_PRESENT")
    neg.require(json.loads(read(V19_DIAGNOSTIC_LEDGER)) == [], "QA_V19_DIAGNOSTIC_WINDOW_PRESENT")


def v19_preservation(read):
    import parser_followup_catalog as census

    v19_histories(read)
    digest = hashlib.sha256(read(census.CATALOG)).hexdigest()
    neg.require(digest == V19_CATALOG, "QA_V19_CATALOG_DRIFT")
    return {"catalog_sha256": digest}


def preservation(db_env):
    import parser_followup_catalog as census

    if v19_selected():
        return v19_preservation(lambda sql: neg.db(sql, db_env))
    if v16_selected():
        return v16_preservation(lambda sql: neg.db(sql, db_env))
    histories(lambda sql: neg.db(sql, db_env))
    digest = previous.catalog(neg.db(census.CATALOG, db_env), after=True)
    return {"catalog_sha256": digest, "diagnostic_history_sha256": DIAGNOSTIC_ROW_SHA}


def deployment_binding(release_sha, run_id, inventory):
    neg.require(re.fullmatch(r"[0-9a-f]{40}", release_sha) is not None
                and re.fullmatch(r"[1-9][0-9]*", run_id) is not None,
                "QA_REPLACEMENT_EVIDENCE_CONTEXT_INVALID")
    parser = next(row for row in inventory["functions"] if row["slug"] == SLUG)
    return {"project_ref": neg.REF, "release_sha": release_sha, "deployment_run_id": run_id,
            "closure_sha256": V16_CLOSURE if v16_selected() else CANDIDATE_CLOSURE, "bundle_sha256": parser["ezbr_sha256"]}


def reviewed_binding():
    run = os.environ.get("QA_REPLACEMENT_RUN", "")
    if not run:
        return None
    neg.require(os.environ.get("QA_AUTHORIZATION") == neg.DISPOSABLE_HELD_AUTHORIZATION,
                "QA_REPLACEMENT_NEGATIVE_AUTH_REQUIRED")
    neg.require(re.fullmatch(r"[1-9][0-9]*", run) is not None, "QA_REPLACEMENT_RUN_INVALID")
    path = Path(os.environ["RUNNER_TEMP"]) / "reviewed-replacement" / "qa-replacement.json"
    neg.require(path.is_file() and path.stat().st_size <= 1024, "QA_REPLACEMENT_EVIDENCE_MISSING")
    value = json.loads(path.read_bytes())
    neg.require(isinstance(value, dict) and set(value) == {
        "project_ref", "release_sha", "deployment_run_id", "closure_sha256", "bundle_sha256"
    }, "QA_REPLACEMENT_EVIDENCE_INVALID")
    # A historical deployment is accepted only for the explicitly pinned
    # v12 or held v19 inventory backed by the unchanged candidate closure.
    import parser_final_smoke as final_smoke

    anchor = not v16_selected() and run == final_smoke.DEPLOYMENT_RUN
    release_sha = final_smoke.DEPLOYMENT_SHA if anchor else os.environ.get("EXPECTED_SHA")
    if v19_selected():
        neg.require(run == V19_DEPLOYMENT_RUN and value["bundle_sha256"] == V19_BUNDLE,
                    "QA_V19_DEPLOYMENT_BUNDLE_DRIFT")
        release_sha = V19_DEPLOYMENT_SHA
    neg.require(not anchor or value["bundle_sha256"] == final_smoke.BUNDLE,
                "QA_REPLACEMENT_DEPLOYMENT_BUNDLE_DRIFT")
    neg.require(value["project_ref"] == neg.REF
                and value["release_sha"] == release_sha
                and value["deployment_run_id"] == run
                and value["closure_sha256"] == (V16_CLOSURE if (v16_selected() or v19_selected()) else CANDIDATE_CLOSURE)
                and isinstance(value["bundle_sha256"], str)
                and re.fullmatch(r"[0-9a-f]{64}", value["bundle_sha256"]),
                "QA_REPLACEMENT_EVIDENCE_MISMATCH")
    return value


def main():
    mode, path = sys.argv[1:]
    path = Path(path)
    if mode in ("before", "after"):
        value = snapshot(mode)
        path.write_text(json.dumps(value, sort_keys=True) + "\n", encoding="utf-8")
    elif mode in ("old-closure", "candidate-closure"):
        old, current = (CANDIDATE_CLOSURE, V16_CLOSURE) if v16_selected() else (OLD_CLOSURE, CANDIDATE_CLOSURE)
        expected = old if mode == "old-closure" else current
        neg.require(json.loads(path.read_bytes())["closureSha256"] == expected,
                    "QA_REPLACEMENT_SOURCE_CLOSURE_DRIFT")
    elif mode == "attest":
        state = json.loads((path.parent / "qa-final-inventory.json").read_bytes())
        value = deployment_binding(os.environ["RELEASE_SHA"], os.environ["GITHUB_RUN_ID"], state)
        path.write_text(json.dumps(value, sort_keys=True) + "\n", encoding="utf-8")
    else:
        raise neg.Denied("QA_REPLACEMENT_MODE_INVALID")
    print("QA_PARSER_REPLACEMENT_PASS:" + mode)


if __name__ == "__main__":
    try:
        main()
    except neg.Denied as exc:
        print("QA_PARSER_REPLACEMENT_STOP:" + str(exc))
        raise SystemExit(1) from None
    except Exception:
        print("QA_PARSER_REPLACEMENT_STOP:INVALID_EVIDENCE")
        raise SystemExit(1) from None
