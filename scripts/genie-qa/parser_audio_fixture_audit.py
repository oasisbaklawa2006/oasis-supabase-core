"""Offline inspection of the exact approved synthetic WAV; never transcribes.

No credentials, provider/HTTP client, database, subprocess or runtime dispatch.
Integrity and signal measurements cannot certify intelligibility or extraction.
"""
import argparse
import array
import base64
import hashlib
import io
import json
import math
import os
from pathlib import Path
import stat
import sys
import wave

MANIFEST_SHA = "ab93b082de284bcb73b1b604eb7413bce5aa0ca89fa852b4f8d057c4e836773e"
WAV_SHA = "3c747d305da3859663f5f71c77113b20b8bba8dcbc7eeb45b6fb7661e84d92bc"
REQUEST_SHA = "6c2444ff8e12c5b3bb9a2788b0f6f4821660f6cad57571ef946e8a06ee7b0567"
NAMES = {"order.png", "order.pdf", "order.wav", "xlsxwriter_formulas.xlsx"}


class AuditDenied(Exception):
    pass


def require(condition, reason):
    if not condition:
        raise AuditDenied(reason)


def read_bounded(path, limit):
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
    require(not path.is_symlink(), "fixture_symlink_denied")
    with os.fdopen(os.open(path, flags), "rb") as handle:
        info = os.fstat(handle.fileno())
        require(stat.S_ISREG(info.st_mode) and 0 < info.st_size <= limit, "fixture_size_or_type_denied")
        raw = handle.read(limit + 1)
    require(0 < len(raw) <= limit, "fixture_size_or_type_denied")
    return raw


def analyze_pcm_wav(raw):
    with wave.open(io.BytesIO(raw), "rb") as audio:
        require(audio.getcomptype() == "NONE" and audio.getnchannels() == 1
                and audio.getsampwidth() == 2 and audio.getframerate() > 0,
                "mono_pcm16_required")
        frames, rate = audio.getnframes(), audio.getframerate()
        data = audio.readframes(frames)
    require(frames > 0 and len(data) == frames * 2, "pcm_frames_missing_or_truncated")
    samples = array.array("h", data)
    if sys.byteorder != "little":
        samples.byteswap()
    require(samples.itemsize == 2, "pcm16_platform_required")
    energy = sum(value * value for value in samples)
    rms = math.sqrt(energy / frames)
    # Exact zeros only; this is a measurement, not a speech/silence classifier.
    first = next((i for i, value in enumerate(samples) if value != 0), frames)
    last = next((i for i, value in enumerate(reversed(samples)) if value != 0), frames)
    return {"channels": 1, "sample_width_bytes": 2, "sample_rate_hz": rate,
            "frames": frames, "duration_seconds": round(frames / rate, 9),
            "peak_pcm16": max(abs(value) for value in samples),
            "rms_dbfs": round(20 * math.log10(rms / 32768), 6) if rms else None,
            "full_scale_samples": sum(value in (-32768, 32767) for value in samples),
            "zero_samples": sum(value == 0 for value in samples),
            "leading_zero_seconds": round(first / rate, 9),
            "trailing_zero_seconds": round(last / rate, 9)}


def inspect_approved_fixture(directory):
    require(directory.is_dir() and not directory.is_symlink(), "fixture_directory_denied")
    manifest_raw = read_bounded(directory / "manifest.json", 4096)
    require(hashlib.sha256(manifest_raw).hexdigest() == MANIFEST_SHA, "unreviewed_manifest")
    manifest = json.loads(manifest_raw)
    require(isinstance(manifest, dict) and set(manifest) == NAMES and manifest["order.wav"] == WAV_SHA,
            "manifest_contract_denied")
    raw = read_bounded(directory / "order.wav", 1048576)
    require(hashlib.sha256(raw).hexdigest() == WAV_SHA, "unreviewed_wav")
    # Match the raw canonical request that both immutable ledger rows reserved.
    request = {"mode": "audio", "mime_type": "audio/wav", "file_name": "order.wav",
               "content_base64": base64.b64encode(raw).decode("ascii"), "locale": "en-IN"}
    request_sha = hashlib.sha256(json.dumps(request, sort_keys=True, separators=(",", ":"),
                                          ensure_ascii=True, allow_nan=False).encode()).hexdigest()
    require(request_sha == REQUEST_SHA, "reviewed_request_binding_changed")
    signal = analyze_pcm_wav(raw)
    require(signal["sample_rate_hz"] == 22050 and signal["frames"] == 72917, "reviewed_pcm_contract_changed")
    return {"status": "integrity_verified_intelligibility_not_assessed", "certified": False,
            "human_listening_review_required": True, "manifest_sha256": MANIFEST_SHA,
            "wav_sha256": WAV_SHA, "request_sha256": request_sha, "signal": signal}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("fixture_directory", type=Path)
    args = parser.parse_args()
    try:
        result = inspect_approved_fixture(args.fixture_directory)
    except AuditDenied as exc:
        print("QA_AUDIO_AUDIT_STOP:" + str(exc), file=sys.stderr)
        return 1
    except (OSError, ValueError, wave.Error, EOFError):
        # Do not echo filenames, raw data or exception text from an input file.
        print("QA_AUDIO_AUDIT_STOP:fixture_unreadable_or_invalid", file=sys.stderr)
        return 1
    print(json.dumps(result, sort_keys=True, allow_nan=False))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
