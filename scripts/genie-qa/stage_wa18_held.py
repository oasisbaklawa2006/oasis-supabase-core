#!/usr/bin/env python3
"""Stage only an unconditionally held QA Edge entrypoint."""
import argparse
from pathlib import Path

ENTRY = "if (import.meta.main) serve(request => handleScanRequest(request));"
HOLD = '''// QA-only commissioning hold. No handler, ledger, or Central invocation.
export function handleHeldScanRequest(): Response {
  return new Response(JSON.stringify({ok: false, error: "qa_commissioning_held"}),
    {status: 503, headers: {"Content-Type": "application/json", "Cache-Control": "no-store"}});
}
if (import.meta.main) serve(() => handleHeldScanRequest());'''

def stage(source, target):
    raw = (source / "index.ts").read_text(encoding="utf-8")
    if raw.count(ENTRY) != 1 or not raw.rstrip().endswith(ENTRY):
        raise ValueError("WA18_QA_ENTRYPOINT_DRIFT")
    dest = target / "supabase/functions/submit-central-scan"
    dest.mkdir(parents=True, exist_ok=False)
    (dest / "index.ts").write_text(raw.replace(ENTRY, HOLD), encoding="utf-8")
    for name in ("centralTransport.ts", "proof.ts"):
        (dest / name).write_bytes((source / name).read_bytes())
    (target / "supabase/config.toml").write_text(
        'project_id = "skhpmltfjgqitntkmclb"\n[functions.submit-central-scan]\nverify_jwt = true\n',
        encoding="utf-8")

if __name__ == "__main__":
    p = argparse.ArgumentParser()
    p.add_argument("source", type=Path)
    p.add_argument("target", type=Path)
    a = p.parse_args()
    stage(a.source, a.target)
