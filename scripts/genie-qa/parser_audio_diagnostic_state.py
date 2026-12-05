"""Owner-only runner handoff. Only encrypted output may leave this directory."""
import json
import os
from pathlib import Path
import stat
import parser_smoke_state as shared
from negative_http_transport import require

FILES = {"intent.json","session.json","active.json","revocation.json","post-attempt.json","post.json","delete.json","result.json","capture.json"}


def directory(env):
    root = Path(env["RUNNER_TEMP"])
    require(root.is_absolute() and root.is_dir() and not root.is_symlink(), "AUDIO_RUNNER_TEMP_INVALID")
    return root / "genie-qa-audio-private"


def write(path, name, value):
    shared.validate_directory(path)
    require(name in FILES, "AUDIO_STATE_NAME_INVALID")
    shared._write(path / name, value)


def read(path, name):
    shared.validate_directory(path)
    require(name in FILES, "AUDIO_STATE_NAME_INVALID")
    with os.fdopen(os.open(path/name, os.O_RDONLY|os.O_NOFOLLOW|os.O_NONBLOCK), "rb") as handle:
        info = os.fstat(handle.fileno())
        require(stat.S_ISREG(info.st_mode) and stat.S_IMODE(info.st_mode)==0o600
                and info.st_uid==os.getuid() and info.st_nlink==1 and 0<info.st_size<=32768,
                "AUDIO_STATE_FILE_INVALID")
        raw = handle.read(32769)
    require(0<len(raw)<=32768, "AUDIO_STATE_SIZE_INVALID")
    value = json.loads(raw)
    require(isinstance(value, dict), "AUDIO_STATE_FORMAT_INVALID")
    return value


def remove(path, *, keep_revocation=False):
    shared.validate_directory(path)
    for name in FILES:
        if not (keep_revocation and name=="revocation.json"):
            (path/name).unlink(missing_ok=True)
    if not keep_revocation:
        path.rmdir()


def output(env, name, value):
    require(name in {"qa-audio-result.enc.json","qa-audio-revocation.json","preflight.json","qa-audio-final.json","qa-audio-artifact-retention.json"},
            "AUDIO_OUTPUT_NAME_INVALID")
    root = directory(env).parent
    shared._write(root/name, value)
