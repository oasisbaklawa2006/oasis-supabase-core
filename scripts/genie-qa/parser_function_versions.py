"""Reviewed QA code identities and bounded secret-induced isolate recycles.

Version is still an exact pin. Only the lifecycle's recorded successful POST
and DELETE may advance it, once each. This is not a general drift allowance.
The starting inventory requires independent source review and recertification.
"""
from negative_http_transport import require

PIN = "06a7ce0c-6c54-4198-a915-021d63549a2f:6:87e9df117c7f65172f7a4e484fdc2e9820981b9e35233bb96e1e80556b8a4e1e"
FIELDS = ("id", "slug", "version", "status", "verify_jwt", "ezbr_sha256")
START = {
    "msg91-otp": ("a48a673d-5a68-4e58-8448-2373d02876d2", 24, False,
                  "47b2b980f89ec5a813dc72e5c4de29128dfb1b4a457ee56d57a3eed3cd5c034f"),
    "buyer-login-gateway": ("6937a49a-6d0d-4186-8455-a1bdaabe2f4b", 16, False,
                            "ebb2a2615f9045e2a71b9a9a0c9e1cba7e503523da1812643e7791e1b3dc0398"),
    "msg91-session-bridge": ("7840aa95-5038-4369-a053-6f27648c4998", 22, False,
                             "47c64fb7996548e59301cff7bfe2886a9e06a3bb41b0ff168676abfd8c0d5ee3"),
    "ai-order-parse": ("06a7ce0c-6c54-4198-a915-021d63549a2f", 6, True,
                       "87e9df117c7f65172f7a4e484fdc2e9820981b9e35233bb96e1e80556b8a4e1e"),
}


def validate(rows, recycles):
    require(type(recycles) is int and recycles in (0, 1, 2), "QA_RECYCLE_COUNT_INVALID")
    require(isinstance(rows, dict) and set(rows) == set(START), "QA_RECYCLE_FUNCTION_SET_DRIFT")
    result = []
    for slug, (identity, version, jwt, digest) in sorted(START.items()):
        row = rows[slug]
        expected = dict(zip(FIELDS, (identity, slug, version + recycles, "ACTIVE", jwt, digest)))
        require(isinstance(row, dict) and type(row.get("version")) is int
                and type(row.get("verify_jwt")) is bool
                and {key: row.get(key) for key in FIELDS} == expected,
                "QA_RECYCLE_FUNCTION_DRIFT:" + slug)
        result.append(expected)
    return result
