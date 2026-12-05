"""QA-only named parser release inventory; never emit secret values or digests."""
import hmac
import json
import os
import re
import sys
from pathlib import Path

from negative_http_transport import BUNDLES, Denied, REF, function_inventory, management, require

FIELDS = ("slug", "version", "status", "verify_jwt", "ezbr_sha256")
PROHIBITED = {"OPENAI_API_KEY", "MSG91_AUTH_KEY", "QA_MSG91_PROVIDER_ENABLED"}


def validate_secret_names(rows):
    require(isinstance(rows, list), "SECRET_INVENTORY_INVALID")
    require(all(isinstance(row, dict) and isinstance(row.get("name"), str) for row in rows),
            "SECRET_INVENTORY_INVALID")
    names = {row["name"] for row in rows}
    require(len(names) == len(rows), "SECRET_INVENTORY_DUPLICATE")
    require("GEMINI_API_KEY" in names, "QA_GEMINI_SECRET_ABSENT")
    require(not names.intersection(PROHIBITED), "PROHIBITED_SECRET_PRESENT")


def approved_credential(rows):
    validate_secret_names(rows)
    approval = os.environ.get("QA_GEMINI_APPROVAL_REFERENCE", "")
    require(re.fullmatch(r"Core#495:QA-PARSER-APPROVED:[1-9][0-9]*", approval) is not None,
            "QA_GEMINI_APPROVAL_INVALID")
    require(approval == os.environ.get("APPROVAL_REFERENCE"), "QA_GEMINI_APPROVAL_MISMATCH")
    expected = os.environ.get("QA_GEMINI_APPROVED_DIGEST", "")
    require(re.fullmatch(r"[0-9a-f]{64}", expected) is not None, "QA_GEMINI_DIGEST_MISSING")
    # Management API v1 names its SHA-256 secret digest field `value`.
    actual = next(row.get("value") for row in rows if row["name"] == "GEMINI_API_KEY")
    require(isinstance(actual, str) and hmac.compare_digest(actual, expected),
            "QA_GEMINI_CREDENTIAL_DRIFT")
    tag_key = os.environ.get("QA_CREDENTIAL_TAG_KEY", "")
    require(re.fullmatch(r"[0-9a-f]{64}", tag_key) is not None, "QA_TAG_KEY_INVALID")
    require(not hmac.compare_digest(tag_key, expected), "QA_TAG_KEY_NOT_INDEPENDENT")
    message = ("genie-qa-credential-v1:" + REF + ":" + approval + ":" + actual).encode()
    return approval, hmac.digest(bytes.fromhex(tag_key), message, "sha256").hex()


def validate_existing(slug, row, version, digest):
    expected = {"slug": slug, "version": version, "status": "ACTIVE",
                "verify_jwt": False, "ezbr_sha256": digest}
    require(type(row.get("version")) is int, "EXISTING_QA_VERSION_INVALID:" + slug)
    require({key: row.get(key) for key in FIELDS} == expected,
            "EXISTING_QA_FUNCTION_DRIFT:" + slug)


def validate_parser(row, expected_version=1):
    require(isinstance(row.get("id"), str) and
            re.fullmatch(r"[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}", row["id"]) is not None,
            "PARSER_ID_INVALID")
    require(row.get("status") == "ACTIVE", "PARSER_STATUS_INVALID")
    require(row.get("verify_jwt") is True, "PARSER_JWT_INVALID")
    require(type(expected_version) is int and expected_version in (1, 2),
            "PARSER_EXPECTED_VERSION_INVALID")
    require(type(row.get("version")) is int and row["version"] == expected_version,
            "PARSER_VERSION_INVALID" if expected_version == 2 else "PARSER_FIRST_VERSION_INVALID")
    require(re.fullmatch(r"[0-9a-f]{64}", str(row.get("ezbr_sha256"))) is not None,
            "PARSER_DIGEST_INVALID")


def snapshot(phase):
    require(REF == "skhpmltfjgqitntkmclb", "WRONG_QA_TARGET")
    require(phase in ("before", "after", "smoke"), "INVALID_PHASE")
    entries = management("secrets")
    approval, credential_tag = approved_credential(entries)
    access = [row.get("value") for row in entries if row["name"] == "GENIE_QA_PARSER_ACCESS"]
    if phase == "smoke":
        approved_tag = os.environ.get("QA_APPROVED_CREDENTIAL_TAG", "")
        require(re.fullmatch(r"[0-9a-f]{64}", approved_tag) is not None and
                hmac.compare_digest(credential_tag, approved_tag), "QA_PREFLIGHT_TAG_DRIFT")
        approved_access = os.environ.get("QA_APPROVED_ACCESS_DIGEST", "")
        require(re.fullmatch(r"[0-9a-f]{64}", approved_access) is not None and
                len(access) == 1 and isinstance(access[0], str) and
                hmac.compare_digest(access[0], approved_access), "QA_PARSER_ACCESS_DRIFT")
    else:
        require(not access, "QA_PARSER_MUST_REMAIN_HELD")
    rows = function_inventory()
    expected = set(BUNDLES)
    if phase in ("after", "smoke"):
        expected.add("ai-order-parse")
    require(set(rows) == expected, "QA_FUNCTION_INVENTORY_DRIFT")
    for slug, (version, digest) in BUNDLES.items():
        validate_existing(slug, rows[slug], version, digest)
    if phase in ("after", "smoke"):
        validate_parser(rows["ai-order-parse"], expected_version=2 if phase == "smoke" else 1)
    return {"project_ref": REF, "credential_approval": approval, "credential_tag": credential_tag,
            "functions": [{key: rows[slug].get(key) for key in
                           (FIELDS + ("id",) if slug == "ai-order-parse" else FIELDS)}
                          for slug in sorted(expected)]}


def observed_parser():
    rows = function_inventory()
    row = rows.get("ai-order-parse")
    if row is None:
        return {"project_ref": REF, "parser_present": False}
    # Record only bounded function metadata, never secret inventory.
    identity = {}
    for field in ("id", "slug", "status", "version", "verify_jwt", "ezbr_sha256"):
        value = row.get(field)
        identity[field] = value if type(value) in (bool, int) or (
            isinstance(value, str) and re.fullmatch(r"[A-Za-z0-9_-]{1,128}", value)
        ) else None
    return {"project_ref": REF, "parser_present": True, "parser": identity}


def smoke_snapshot():
    require(REF == "skhpmltfjgqitntkmclb", "WRONG_QA_TARGET")
    pin = os.environ.get("QA_APPROVED_PARSER_BUNDLE", "")
    require(re.fullmatch(r"[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}:2:[0-9a-f]{64}", pin) is not None,
            "QA_PARSER_PIN_INVALID")
    evidence = snapshot("smoke")
    parsers = [row for row in evidence["functions"] if row.get("slug") == "ai-order-parse"]
    require(len(parsers) == 1, "QA_PARSER_ABSENT")
    parser = parsers[0]
    identity, _, digest = pin.split(":")
    require(type(parser.get("version")) is int and parser == {
                "id": identity, "slug": "ai-order-parse", "status": "ACTIVE",
                "version": 2, "verify_jwt": True, "ezbr_sha256": digest},
            "QA_APPROVED_PARSER_DRIFT")
    return {"inventory": evidence, "parser": parser}


def main():
    require(len(sys.argv) == 3, "INVALID_ARGUMENT_COUNT")
    phase = sys.argv[1]
    if phase == "observe":
        result = observed_parser()
    elif phase == "smoke":
        result = smoke_snapshot()
    else:
        result = snapshot(phase)
    Path(sys.argv[2]).write_text(json.dumps(result, sort_keys=True) + "\n",
                                 encoding="utf-8")
    print("QA_PARSER_INVENTORY_PASS:" + phase)


if __name__ == "__main__":
    try:
        main()
    except Denied as exc:
        print("QA_PARSER_INVENTORY_STOP:" + str(exc))
        raise SystemExit(1) from None
    except Exception:
        print("QA_PARSER_INVENTORY_STOP:UNEXPECTED_FAILURE")
        raise SystemExit(1) from None
