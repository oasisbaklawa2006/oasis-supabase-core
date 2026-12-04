"""QA-only named parser release inventory; never emit secret values or digests."""
import json
import os
import sys
from pathlib import Path

from negative_http_transport import BUNDLES, REF, management, require


def snapshot(phase):
    require(REF == "skhpmltfjgqitntkmclb", "WRONG_QA_TARGET")
    secrets = management("secrets")
    require(isinstance(secrets, list) and all(isinstance(s, dict) and isinstance(s.get("name"), str) for s in secrets), "SECRET_INVENTORY_INVALID")
    names = {s["name"] for s in secrets}
    require("GEMINI_API_KEY" in names, "QA_GEMINI_SECRET_ABSENT")
    require(not names.intersection({"OPENAI_API_KEY", "MSG91_AUTH_KEY", "QA_MSG91_PROVIDER_ENABLED"}), "PROHIBITED_SECRET_PRESENT")
    functions = management("functions")
    require(isinstance(functions, list) and all(isinstance(f, dict) and isinstance(f.get("slug"), str) for f in functions), "FUNCTION_INVENTORY_INVALID")
    by_slug = {f["slug"]: f for f in functions}
    expected = set(BUNDLES) | ({"ai-order-parse"} if phase == "after" else set())
    require(len(functions) == len(expected) and set(by_slug) == expected, "QA_FUNCTION_INVENTORY_DRIFT")
    for slug, (version, digest) in BUNDLES.items():
        row = by_slug[slug]
        require(row.get("version") == version and row.get("ezbr_sha256") == digest and row.get("verify_jwt") is False and row.get("status") == "ACTIVE", "EXISTING_QA_FUNCTION_DRIFT:" + slug)
    if phase == "after":
        row = by_slug["ai-order-parse"]
        require(row.get("status") == "ACTIVE" and row.get("verify_jwt") is True and type(row.get("version")) is int and bool(row.get("ezbr_sha256")), "PARSER_POST_DEPLOY_INVALID")
    return {"project_ref": REF, "gemini_secret_name_present": True,
            "functions": [{k: by_slug[slug].get(k) for k in ("slug", "version", "status", "verify_jwt", "ezbr_sha256")} for slug in sorted(expected)]}


if __name__ == "__main__":
    require(len(sys.argv) == 3 and sys.argv[1] in ("before", "after"), "INVALID_PHASE")
    Path(sys.argv[2]).write_text(json.dumps(snapshot(sys.argv[1]), sort_keys=True) + "\n")
    print("QA_PARSER_INVENTORY_PASS:" + sys.argv[1])
