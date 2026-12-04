"""QA-only named parser release inventory; never emit secret values or digests."""
import json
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


def validate_existing(slug, row, version, digest):
    expected = {"slug": slug, "version": version, "status": "ACTIVE",
                "verify_jwt": False, "ezbr_sha256": digest}
    require(type(row.get("version")) is int, "EXISTING_QA_VERSION_INVALID:" + slug)
    require({key: row.get(key) for key in FIELDS} == expected,
            "EXISTING_QA_FUNCTION_DRIFT:" + slug)


def validate_parser(row):
    require(row.get("status") == "ACTIVE", "PARSER_STATUS_INVALID")
    require(row.get("verify_jwt") is True, "PARSER_JWT_INVALID")
    require(type(row.get("version")) is int and row["version"] == 1,
            "PARSER_FIRST_VERSION_INVALID")
    require(re.fullmatch(r"[0-9a-f]{64}", str(row.get("ezbr_sha256"))) is not None,
            "PARSER_DIGEST_INVALID")


def snapshot(phase):
    require(REF == "skhpmltfjgqitntkmclb", "WRONG_QA_TARGET")
    require(phase in ("before", "after"), "INVALID_PHASE")
    validate_secret_names(management("secrets"))
    rows = function_inventory()
    expected = set(BUNDLES)
    if phase == "after":
        expected.add("ai-order-parse")
    require(set(rows) == expected, "QA_FUNCTION_INVENTORY_DRIFT")
    for slug, (version, digest) in BUNDLES.items():
        validate_existing(slug, rows[slug], version, digest)
    if phase == "after":
        validate_parser(rows["ai-order-parse"])
    return {"project_ref": REF, "gemini_secret_name_present": True,
            "functions": [{key: rows[slug].get(key) for key in FIELDS}
                          for slug in sorted(expected)]}


def main():
    require(len(sys.argv) == 3, "INVALID_ARGUMENT_COUNT")
    phase = sys.argv[1]
    Path(sys.argv[2]).write_text(json.dumps(snapshot(phase), sort_keys=True) + "\n",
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
