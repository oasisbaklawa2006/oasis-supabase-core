"""Bounded synthetic Genie QA runtime smoke, no DB/cart writes or token minting.

Run only with reviewed provider budget/retention approval and existing QA sessions.
Use synthetic fixtures from the operator's approved evidence directory.
"""
import base64
import hashlib
import json
import os
from pathlib import Path

from negative_http_transport import BASE, http, require

ROOT = Path(__file__).resolve().parents[2]
ENDPOINT = BASE + "/functions/v1/ai-order-parse"
MIME_XLSX = "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"


def main():
    require(os.environ.get("GENIE_QA_SYNTHETIC_SMOKE_APPROVED") == "true", "PROVIDER_SMOKE_NOT_APPROVED")
    key = os.environ["QA_PUBLISHABLE_KEY"]
    require(key.startswith("sb_publishable_"), "PUBLIC_KEY_REQUIRED")
    auth_a = os.environ["QA_BUYER_A_JWT"]
    auth_b = os.environ["QA_BUYER_B_JWT"]
    denied = os.environ["QA_INELIGIBLE_JWT"]
    require(len({auth_a, auth_b, denied}) == 3, "DISTINCT_QA_SESSIONS_REQUIRED")

    def headers(token=None):
        return {"apikey": key, **({"Authorization": "Bearer " + token} if token else {})}

    def identity(token):
        status, body = http(BASE + "/auth/v1/user", headers(token))
        require(status == 200 and isinstance(body, dict) and isinstance(body.get("id"), str), "QA_AUTH_IDENTITY_FAILED")
        status, company = http(BASE + "/rest/v1/rpc/customer_buyer_eligible_company_id", headers(token), {}, method="POST")
        require(status == 200, "QA_ELIGIBILITY_RPC_FAILED")
        return body["id"], company

    a, b, d = (identity(token) for token in (auth_a, auth_b, denied))
    require(len({a[0], b[0], d[0]}) == 3 and isinstance(a[1], str) and isinstance(b[1], str) and a[1] != b[1] and d[1] is None, "QA_SCOPE_FIXTURES_INVALID")

    def probe(label, token, request, expected_status, expected_lines=None):
        status, body = http(ENDPOINT, headers(token), request, method="POST", timeout=110)
        require(status == expected_status and isinstance(body, dict), "HTTP_UNEXPECTED:" + label)
        if expected_lines is not None:
            require(body.get("ok") is True and isinstance(body.get("lines"), list), "INVALID_RESULT:" + label)
            def canonical(lines):
                return sorted((str(x["productName"]).strip().casefold(), float(x["quantity"]), str(x["uom"]).strip().casefold()) for x in lines)
            require(canonical(body["lines"]) == canonical(expected_lines), "UNEXPECTED_LINES:" + label)
        else:
            require(body.get("ok") is not True and not body.get("lines"), "DENIAL_FAILED:" + label)
        print(label + ":HTTP_" + str(status) + ":PASS")

    order = {"mode": "text", "text": "Synthetic Genie Cashew 9 kg", "locale": "en-IN"}
    expected = [{"productName": "Synthetic Genie Cashew", "quantity": 9, "uom": "kg"}]
    probe("missing_jwt", None, order, 401)
    probe("invalid_jwt", "invalid.jwt.value", order, 401)
    probe("ineligible", denied, order, 401)
    probe("missing_quantity_field", auth_a, {"mode": "text"}, 400)
    probe("spoofed_png", auth_a, {"mode": "image", "mime_type": "image/png", "content_base64": "YWJjZA=="}, 400)
    probe("unsupported_xls", auth_a, {"mode": "document", "mime_type": "application/vnd.ms-excel", "content_base64": "YWJjZA=="}, 400)
    fixture_dir = Path(os.environ["QA_SYNTHETIC_FIXTURE_DIR"])
    manifest = json.loads((fixture_dir / "manifest.json").read_text())
    cases = []
    for name, mode, mime in (("order.png", "image", "image/png"), ("order.pdf", "document", "application/pdf"), ("order.wav", "audio", "audio/wav")):
        file = fixture_dir / name
        require(file.is_file() and file.stat().st_size <= 1024 * 1024, "FIXTURE_INVALID:" + name)
        data = file.read_bytes()
        require(hashlib.sha256(data).hexdigest() == manifest[name], "FIXTURE_DIGEST_MISMATCH:" + name)
        cases.append((name, {"mode": mode, "mime_type": mime, "file_name": name, "content_base64": base64.b64encode(data).decode(), "locale": "en-IN"}))
    # Six positive calls total, at most 18 provider attempts under the source retry policy.
    probe("text_a", auth_a, order, 200, expected)
    probe("text_b", auth_b, order, 200, expected)
    for name, body in cases:
        probe(name, auth_a, body, 200, expected)
    fixture = ROOT / "supabase/functions/_shared/fixtures/genie-xlsx/xlsxwriter_formulas.xlsx"
    body = {"mode": "document", "mime_type": MIME_XLSX, "file_name": fixture.name,
            "content_base64": base64.b64encode(fixture.read_bytes()).decode(), "locale": "en-IN"}
    probe("xlsx", auth_a, body, 200, [{"productName": "Kaju Katli", "quantity": 4, "uom": "kg"}, {"productName": "बादाम बकलावा", "quantity": 1.5, "uom": "kg"}])
    print("QA_PARSER_SYNTHETIC_SMOKE_PASS; no commercial commit invoked")


if __name__ == "__main__":
    main()
