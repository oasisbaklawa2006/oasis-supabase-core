import array
import ast
import io
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch
import wave

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "genie-qa"))
import parser_audio_fixture_audit as audit


def wav(samples, *, channels=1, width=2):
    out = io.BytesIO()
    with wave.open(out, "wb") as audio:
        audio.setnchannels(channels)
        audio.setsampwidth(width)
        audio.setframerate(1000)
        data = array.array("h", samples)
        if sys.byteorder != "little":
            data.byteswap()
        audio.writeframes(data.tobytes())
    return out.getvalue()


class AudioAuditTests(unittest.TestCase):
    def test_signal_measurements_do_not_assert_intelligibility(self):
        result = audit.analyze_pcm_wav(wav([0, 0, 1000, -1000, 0]))
        self.assertEqual(result["frames"], 5)
        self.assertEqual(result["duration_seconds"], 0.005)
        self.assertEqual(result["peak_pcm16"], 1000)
        self.assertEqual(result["full_scale_samples"], 0)
        self.assertEqual(result["leading_zero_seconds"], 0.002)
        self.assertEqual(result["trailing_zero_seconds"], 0.001)
        self.assertNotIn("transcript", result)
        self.assertNotIn("certified", result)

    def test_silence_and_clipping_measurements_remain_json_safe(self):
        silence = audit.analyze_pcm_wav(wav([0, 0]))
        self.assertIsNone(silence["rms_dbfs"])
        self.assertEqual(silence["zero_samples"], 2)
        json.dumps(silence, allow_nan=False)
        clipped = audit.analyze_pcm_wav(wav([-32768, 32767, 0]))
        self.assertEqual(clipped["full_scale_samples"], 2)
        self.assertEqual(clipped["peak_pcm16"], 32768)

    def test_unsupported_or_truncated_audio_is_rejected(self):
        for raw in (wav([]), wav([1, 2], channels=2), wav([1, 2], width=1), wav([1, 2])[:-2], b"not audio"):
            with self.subTest(length=len(raw)), self.assertRaises((audit.AuditDenied, wave.Error, EOFError)):
                audit.analyze_pcm_wav(raw)

    def test_unreviewed_fixture_and_approval_overrides_are_denied(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp)
            (path / "manifest.json").write_text('{"order.wav":"unreviewed"}')
            with patch.dict(os.environ, {"QA_AUDIO_MANIFEST_SHA": "override", "QA_AUTHORIZATION": "override"}):
                with self.assertRaisesRegex(audit.AuditDenied, "unreviewed_manifest"):
                    audit.inspect_approved_fixture(path)

    def test_reads_are_bounded_and_symlinks_denied(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "file"
            for data in (b"", b"too long"):
                path.write_bytes(data)
                with self.assertRaises(audit.AuditDenied):
                    audit.read_bounded(path, 4)
            path.write_bytes(b"safe")
            self.assertEqual(audit.read_bounded(path, 4), b"safe")
            if os.name == "posix":
                linked = Path(tmp) / "linked"
                linked.symlink_to(path)
                with self.assertRaises(audit.AuditDenied):
                    audit.read_bounded(linked, 4)
                fifo = Path(tmp) / "fifo"
                os.mkfifo(fifo)
                with self.assertRaises(audit.AuditDenied):
                    audit.read_bounded(fifo, 4)

    def test_offline_module_has_no_execution_or_network_dependency(self):
        tree = ast.parse(Path(audit.__file__).read_text())
        imports = {name.name for node in ast.walk(tree) if isinstance(node, ast.Import) for name in node.names}
        imports.update(node.module for node in ast.walk(tree) if isinstance(node, ast.ImportFrom))
        self.assertLessEqual(imports, {"argparse", "array", "base64", "hashlib", "io", "json", "math", "os", "pathlib", "stat", "sys", "wave"})
        calls = {node.func.id for node in ast.walk(tree) if isinstance(node, ast.Call) and isinstance(node.func, ast.Name)}
        self.assertFalse(calls.intersection({"eval", "exec", "__import__", "compile"}))


if __name__ == "__main__":
    unittest.main()
