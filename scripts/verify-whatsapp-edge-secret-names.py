#!/usr/bin/env python3
"""Verify names only; never print secret values or certify callback credentials."""
import sys

REQUIRED = (
    "WHATSAPP_API_URL",
    "WHATSAPP_API_KEY",
    "WHATSAPP_CHANNEL_ID",
    "WHATSAPP_ACCESS_TOKEN",
    "WHATSAPP_WABA_ID",
    "WHATSAPP_WEBHOOK_VERIFY_TOKEN",
    "CLICK2API_API_KEY",
    "CLICK2API_ACCESS_TOKEN",
)
META_ALIASES = frozenset({"WHATSAPP_APP_SECRET", "WHATSAPP_META_APP_SECRET"})


def main():
    if len(sys.argv) != 2 or sys.argv[1] not in ("click2api", "direct_meta"):
        print("Unsupported WhatsApp verification scope", file=sys.stderr)
        return 2
    scope = sys.argv[1]
    names = {line.strip() for line in sys.stdin}
    missing = [name for name in REQUIRED if name not in names]
    if missing:
        for name in missing:
            print(f"Supabase secret name missing: {name}", file=sys.stderr)
        return 1
    if scope == "direct_meta":
        if not META_ALIASES.intersection(names):
            print("Direct Meta secret name missing: require one App Secret alias", file=sys.stderr)
            return 1
        print("Click2API baseline and direct Meta App Secret name present; runtime recertification still required.")
    else:
        print("All required Click2API integration secret names are present in Supabase production.")
        print("Direct Meta callback not certified by this scope; HMAC authentication remains mandatory.")
    print("Secret names only: credential validity not verified.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
