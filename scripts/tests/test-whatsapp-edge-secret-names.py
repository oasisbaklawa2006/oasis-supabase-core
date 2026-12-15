#!/usr/bin/env python3
"""Offline tests for the real name-only verification command."""
from pathlib import Path
import subprocess
import sys
import unittest

SCRIPT = Path(__file__).resolve().parents[1] / "verify-whatsapp-edge-secret-names.py"
BASELINE = {
    "WHATSAPP_API_URL", "WHATSAPP_API_KEY", "WHATSAPP_CHANNEL_ID",
    "WHATSAPP_ACCESS_TOKEN", "WHATSAPP_WABA_ID", "WHATSAPP_WEBHOOK_VERIFY_TOKEN",
    "CLICK2API_API_KEY", "CLICK2API_ACCESS_TOKEN",
}
ALIASES = {"WHATSAPP_APP_SECRET", "WHATSAPP_META_APP_SECRET"}


class SecretNameTests(unittest.TestCase):
    def run_check(self, scope, names):
        return subprocess.run(
            [sys.executable, str(SCRIPT), scope],
            input="\n".join(sorted(names)) + "\n", text=True,
            capture_output=True, check=False,
        )

    def test_click2api_requires_no_meta_alias(self):
        result = self.run_check("click2api", BASELINE)
        self.assertEqual(result.returncode, 0)
        self.assertIn("Direct Meta callback not certified", result.stdout)
        self.assertIn("credential validity not verified", result.stdout)

    def test_every_baseline_name_required_in_both_modes(self):
        for scope in ("click2api", "direct_meta"):
            for name in BASELINE:
                with self.subTest(scope=scope, name=name):
                    result = self.run_check(scope, (BASELINE - {name}) | ALIASES)
                    self.assertEqual(result.returncode, 1)
                    self.assertIn(f"missing: {name}", result.stderr)

    def test_direct_meta_requires_at_least_one_exact_alias(self):
        for aliases in (set(), {"WHATSAPP_APP_SECRET_OLD"}):
            self.assertEqual(self.run_check("direct_meta", BASELINE | aliases).returncode, 1)
        for aliases in ({name} for name in ALIASES):
            result = self.run_check("direct_meta", BASELINE | aliases)
            self.assertEqual(result.returncode, 0)
            self.assertIn("runtime recertification still required", result.stdout)
        self.assertEqual(self.run_check("direct_meta", BASELINE | ALIASES).returncode, 0)

    def test_unknown_scope_and_empty_inventory_fail_closed(self):
        self.assertEqual(self.run_check("unknown", BASELINE | ALIASES).returncode, 2)
        self.assertEqual(self.run_check("click2api", set()).returncode, 1)

    def test_inventory_values_are_not_echoed_or_accepted_as_names(self):
        marker = "synthetic-value-not-for-output"
        result = self.run_check("click2api", (BASELINE - {"WHATSAPP_API_KEY"}) | {f"WHATSAPP_API_KEY={marker}"})
        self.assertEqual(result.returncode, 1)
        self.assertNotIn(marker, result.stdout + result.stderr)


if __name__ == "__main__":
    unittest.main()
