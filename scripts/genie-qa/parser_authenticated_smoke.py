"""Bounded synthetic Genie QA smoke: no cart commits or credential minting."""
import base64
import hashlib
import json
import math
import os
import re
import secrets
from pathlib import Path

from negative_http_transport import BASE, Denied, http, require

ROOT = Path(__file__).resolve().parents[2]
ENDPOINT = BASE + "/functions/v1/ai-order-parse"
MIME_XLSX = "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
ORDER = {"mode": "text", "text": "Synthetic Genie Cashew 9 kg", "locale": "en-IN"}
EXPECTED = [("synthetic genie cashew", 9, "kg")]
MEDIA = (("order.png", "image", "image/png"),
         ("order.pdf", "document", "application/pdf"),
         ("order.wav", "audio", "audio/wav"),
         ("xlsxwriter_formulas.xlsx", "document", MIME_XLSX))
EXPECTED_XLSX = [("kaju katli", 4, "kg"), ("बादाम बकलावा", 1.5, "kg")]
# The reviewed WAV says "kilograms"; the text/image/PDF fixture says "kg".
# This oracle accepts that exact unit equivalence, never quantity conversion,
# product-name aliases, transliteration or fuzzy matching.
UNIT_ALIASES = {"kg": "kg", "kilogram": "kg", "kilograms": "kg"}
SYNTHETIC_LABELS = {"text_a", "text_b", *(row[0] for row in MEDIA)}


def canonical_unit(value):
    value = value.strip().casefold()
    return UNIT_ALIASES.get(value, value)


def headers(key, token=None):
    result = {"apikey": key}
    if token:
        result["Authorization"] = "Bearer " + token
    return result


def identity(key, token):
    status, body = http(BASE + "/auth/v1/user", headers(key, token))
    require(status == 200 and isinstance(body, dict), "QA_AUTH_IDENTITY_FAILED")
    require(isinstance(body.get("id"), str), "QA_AUTH_IDENTITY_FAILED")
    status, company = http(BASE + "/rest/v1/rpc/customer_buyer_eligible_company_id",
                           headers(key, token), {}, method="POST")
    require(status == 200, "QA_ELIGIBILITY_RPC_FAILED")
    return body["id"], company


def verify_identities(key, tokens):
    require(len(set(tokens)) == 3, "DISTINCT_QA_SESSIONS_REQUIRED")
    a, b, denied = (identity(key, token) for token in tokens)
    require(len({a[0], b[0], denied[0]}) == 3, "QA_IDENTITY_COLLISION")
    require(isinstance(a[1], str) and bool(a[1]), "QA_BUYER_A_INELIGIBLE")
    require(isinstance(b[1], str) and bool(b[1]), "QA_BUYER_B_INELIGIBLE")
    require(a[1] != b[1] and denied[1] is None, "QA_SCOPE_FIXTURES_INVALID")


def canonical_lines(lines):
    require(isinstance(lines, list) and len(lines) <= 50, "INVALID_RESULT_LINES")
    normalized = []
    for line in lines:
        require(isinstance(line, dict), "INVALID_RESULT_LINE")
        require(set(line) == {"productName", "quantity", "uom"}, "INVALID_RESULT_FIELDS")
        quantity = line["quantity"]
        require(type(quantity) in (int, float), "INVALID_RESULT_QUANTITY")
        require(math.isfinite(quantity) and 0 < quantity <= 1000000,
                "INVALID_RESULT_QUANTITY")
        name, unit = line["productName"], line["uom"]
        require(isinstance(name, str) and isinstance(unit, str), "INVALID_RESULT_TEXT")
        normalized.append((name.strip().casefold(), quantity, canonical_unit(unit)))
    return sorted(normalized)


def verify_expected_lines(lines, expected_lines, label):
    actual = canonical_lines(lines)
    expected = sorted((name.strip().casefold(), quantity, canonical_unit(unit))
                      for name, quantity, unit in expected_lines)
    if actual != expected and label in SYNTHETIC_LABELS:
        # Bounded diagnostic metadata only. Never print names, quantities,
        # provider bodies, evidence, credentials or a buyer's returned text.
        fields = ("product", "quantity", "unit")
        mismatch = [name for index, name in enumerate(fields)
                    if sorted(row[index] for row in actual) != sorted(row[index] for row in expected)]
        if len(actual) != len(expected):
            mismatch.append("count")
        if not mismatch:
            mismatch.append("association")
        print("QA_SYNTHETIC_LINES_MISMATCH:" + label + ":" + ",".join(mismatch) +
              ":actual_count=" + str(len(actual)) + ":expected_count=" + str(len(expected)), flush=True)
    require(actual == expected, "UNEXPECTED_LINES:" + label)


def verify_response(status, body, expected_status, expected_lines, label):
    require(status == expected_status and isinstance(body, dict), "HTTP_UNEXPECTED:" + label)
    if expected_lines is None:
        require(body.get("ok") is not True and not body.get("lines"), "DENIAL_FAILED:" + label)
        if label in ("missing_jwt", "invalid_jwt", "ineligible"):
            handler = body.get("ok") is False and body.get("error") == "unauthorized"
            message = body.get("message", body.get("msg", ""))
            gateway = ("ok" not in body and isinstance(message, str)
                       and re.search(r"jwt|token|header|authoriz", message, re.I) is not None
                       and re.search(r"api[ _-]?key", json.dumps(body), re.I) is None)
            if label == "invalid_jwt":
                invalid = re.fullmatch(
                    r"(?:invalid jwt|invalid token(?: or protected header formatting)?|jwt malformed|malformed jwt)\.?",
                    message.strip(), re.I) if isinstance(message, str) else None
                require(gateway and invalid is not None, "JWT_GATEWAY_REJECTION_NOT_PROVEN")
            elif label == "ineligible":
                require(handler, "PARSER_UNAUTHORIZED_NOT_PROVEN")
            else:
                require(handler or gateway, "MISSING_JWT_DENIAL_NOT_PROVEN")
        if expected_status == 429:
            require(body == {"ok": False, "error": "QA request not authorized"},
                    "QA_LEDGER_DENIAL_NOT_PROVEN:" + label)
        validation_errors = {"missing_text": "text is required",
                             "spoofed_png": "media content does not match declared mime_type",
                             "unsupported_xls": "unsupported document mime_type"}
        if label in validation_errors:
            require(body.get("ok") is False and body.get("error") == validation_errors[label],
                    "PARSER_VALIDATION_NOT_PROVEN:" + label)
    else:
        require(body.get("ok") is True, "INVALID_RESULT:" + label)
        verify_expected_lines(body.get("lines"), expected_lines, label)


MAX_QA_REQUEST_BYTES = 1_500_000


def request_bytes(request):
    """One exact UTF-8 representation shared by the ledger and transport."""
    raw = json.dumps(request, sort_keys=True, separators=(",", ":"),
                     ensure_ascii=True, allow_nan=False).encode("utf-8")
    require(0 < len(raw) <= MAX_QA_REQUEST_BYTES, "QA_REQUEST_SIZE_INVALID")
    return raw


def probe(key, label, token, request, expected_status, expected_lines=None, *, timeout=110):
    status, body = http(ENDPOINT, headers(key, token), raw=request_bytes(request),
                        method="POST", timeout=timeout)
    verify_response(status, body, expected_status, expected_lines, label)
    print(label + ":HTTP_" + str(status) + ":PASS")


def media_request(name, mode, mime, data):
    return {"mode": mode, "mime_type": mime, "file_name": name,
            "content_base64": base64.b64encode(data).decode("ascii"), "locale": "en-IN"}


def verified_media(directory, approved_manifest_digest):
    directory = directory.resolve(strict=True)
    manifest_path = directory / "manifest.json"
    require(manifest_path.is_file() and not manifest_path.is_symlink(), "FIXTURE_MANIFEST_INVALID")
    with manifest_path.open("rb") as handle:
        manifest_bytes = handle.read(4097)
    require(len(manifest_bytes) <= 4096, "FIXTURE_MANIFEST_TOO_LARGE")
    require(re.fullmatch(r"[0-9a-f]{64}", approved_manifest_digest) is not None,
            "APPROVED_MANIFEST_DIGEST_INVALID")
    require(hashlib.sha256(manifest_bytes).hexdigest() == approved_manifest_digest,
            "UNREVIEWED_FIXTURE_MANIFEST")
    manifest = json.loads(manifest_bytes)
    require(isinstance(manifest, dict) and set(manifest) == {row[0] for row in MEDIA},
            "FIXTURE_MANIFEST_INVALID")
    cases = []
    for name, mode, mime in MEDIA:
        path = (ROOT / "supabase/functions/_shared/fixtures/genie-xlsx" / name
                if mime == MIME_XLSX else directory / name)
        require(path.is_file() and not path.is_symlink() and 0 < path.stat().st_size <= 1048576,
                "FIXTURE_INVALID:" + name)
        with path.open("rb") as handle:
            data = handle.read(1048577)
        require(0 < len(data) <= 1048576, "FIXTURE_INVALID:" + name)
        require(hashlib.sha256(data).hexdigest() == manifest[name],
                "FIXTURE_DIGEST_MISMATCH:" + name)
        cases.append((name, media_request(name, mode, mime, data),
                      EXPECTED_XLSX if mime == MIME_XLSX else EXPECTED))
    return cases


def approved_request_digests(directory, approved_manifest_digest):
    """Data-only five digest plan; never opens a session or calls a provider."""
    cases = verified_media(directory, approved_manifest_digest)
    labels = ("png_sha", "pdf_sha", "wav_sha", "xlsx_sha")
    result = {"text_sha": hashlib.sha256(request_bytes(ORDER)).hexdigest()}
    for label, (_, request, _) in zip(labels, cases, strict=True):
        result[label] = hashlib.sha256(request_bytes(request)).hexdigest()
    require(len(set(result.values())) == 5, "QA_REQUEST_DIGEST_COLLISION")
    return result


def negative_probes(key, buyer, denied):
    probe(key, "missing_jwt", None, ORDER, 401)
    # A random single-segment value is deliberately not a JWT or credential.
    probe(key, "invalid_jwt", secrets.token_urlsafe(24), ORDER, 401)
    probe(key, "ineligible", denied, ORDER, 401)
    probe(key, "missing_text", buyer, {"mode": "text"}, 400)
    probe(key, "spoofed_png", buyer, media_request("invalid.png", "image", "image/png", b"abcd"), 400)
    probe(key, "unsupported_xls", buyer, media_request("invalid.xls", "document", "application/vnd.ms-excel", b"abcd"), 400)


def run_probes(key, tokens, directory, manifest_digest, *, approved, wav_timeout=110, include_wav=True):
    """Fixed synthetic probes; no shell, process launch or privileged credentials."""
    require(approved is True, "PROVIDER_SMOKE_NOT_APPROVED")
    require(re.fullmatch(r"sb_publishable_[A-Za-z0-9_-]+", key) is not None, "PUBLIC_KEY_REQUIRED")
    a, b, denied = tokens
    cases = verified_media(directory, manifest_digest)
    verify_identities(key, tokens)
    negative_probes(key, a, denied)
    # B has only its text slot, not A's media slots. This exact fixture
    # must fail at the ledger before any provider call or slot consumption.
    probe(key, "cross_buyer_media", b, cases[0][1], 429)
    # No transport retry. The five-slot QA gate omits audio.
    probe(key, "text_a", a, ORDER, 200, EXPECTED)
    probe(key, "text_b", b, ORDER, 200, EXPECTED)
    for name, request, expected in cases:
        if name == "order.wav" and not include_wav:
            continue
        if name == "order.wav" and wav_timeout != 110:
            probe(key, name, a, request, 200, expected, timeout=wav_timeout)
        else:
            probe(key, name, a, request, 200, expected)
    # Replay is denied even with valid identity, access policy and raw bytes.
    probe(key, "replay_text_a", a, ORDER, 429)
    probe(key, "replay_text_b", b, ORDER, 429)
    if not include_wav:
        print("QA_PARSER_FIVE_SLOT_SMOKE_PASS")
    print("QA_PARSER_SYNTHETIC_SMOKE_PASS; no commercial commit invoked")


def main():
    run_probes(
        os.environ["QA_PUBLISHABLE_KEY"],
        tuple(os.environ[name] for name in ("QA_BUYER_A_JWT", "QA_BUYER_B_JWT", "QA_INELIGIBLE_JWT")),
        Path(os.environ["QA_SYNTHETIC_FIXTURE_DIR"]),
        os.environ["QA_APPROVED_MANIFEST_SHA256"],
        approved=os.environ.get("GENIE_QA_SYNTHETIC_SMOKE_APPROVED") == "true",
    )


if __name__ == "__main__":
    try:
        main()
    except Denied as exc:
        print("QA_PARSER_SMOKE_STOP:" + str(exc))
        raise SystemExit(1) from None
    except Exception:
        print("QA_PARSER_SMOKE_STOP:UNEXPECTED_FAILURE")
        raise SystemExit(1) from None
