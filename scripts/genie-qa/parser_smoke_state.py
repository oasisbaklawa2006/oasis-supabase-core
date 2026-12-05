"""Private runner-local state for the protected smoke workflow.

No outputs, logs, cache, artifacts or repository writes. The workflow passes
a fixed runner-local directory across its provision, probe and cleanup steps.
"""
import json
import os
from pathlib import Path
import stat

from negative_http_transport import require

FILES = ("intent.json", "sessions.json", "active.json", "revocation.json",
         "version-post-attempt.json", "version-post.json", "version-delete.json")
# Digest-only copy of revocation.json, written beside (never inside) the private
# directory so the workflow can upload it for separately authorized recovery.
EXPORT = "parser-smoke-revocation.json"
MAX_BYTES = 32768


def directory(env):
    root = Path(env["RUNNER_TEMP"])
    require(root.is_absolute() and root.is_dir() and not root.is_symlink(),
            "QA_SMOKE_RUNNER_TEMP_INVALID")
    return root / "genie-qa-smoke-private"


def create(path):
    path.mkdir(mode=0o700, exist_ok=False)
    validate_directory(path)


def validate_directory(path):
    info = path.lstat()
    require(stat.S_ISDIR(info.st_mode) and stat.S_IMODE(info.st_mode) == 0o700
            and info.st_uid == os.getuid(), "QA_SMOKE_STATE_DIRECTORY_INVALID")


def _write(target, data):
    raw = json.dumps(data, sort_keys=True, separators=(",", ":")).encode()
    require(0 < len(raw) <= MAX_BYTES, "QA_SMOKE_STATE_SIZE_INVALID")
    with os.fdopen(os.open(target, os.O_WRONLY | os.O_CREAT |
                          os.O_EXCL | os.O_NOFOLLOW, 0o600), "wb") as handle:
        handle.write(raw)
        handle.flush()
        os.fsync(handle.fileno())


def write(path, name, data):
    validate_directory(path)
    require(name in FILES, "QA_SMOKE_STATE_NAME_INVALID")
    _write(path / name, data)


def export_record(path, data):
    """Write the digest-only recovery record next to the private directory."""
    validate_directory(path)
    parent = path.parent
    require(parent.is_absolute() and parent.is_dir() and not parent.is_symlink(),
            "QA_SMOKE_RUNNER_TEMP_INVALID")
    _write(parent / EXPORT, data)


def read_record(target):
    """Read a downloaded recovery record. Content is validated by the caller."""
    target = Path(target)
    require(target.is_absolute() and target.name == EXPORT, "QA_SMOKE_STATE_NAME_INVALID")
    with os.fdopen(os.open(target, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as handle:
        info = os.fstat(handle.fileno())
        require(stat.S_ISREG(info.st_mode) and 0 < info.st_size <= MAX_BYTES,
                "QA_SMOKE_STATE_FILE_INVALID")
        raw = handle.read(MAX_BYTES + 1)
    require(0 < len(raw) <= MAX_BYTES, "QA_SMOKE_STATE_SIZE_INVALID")
    value = json.loads(raw)
    require(isinstance(value, dict), "QA_SMOKE_STATE_FORMAT_INVALID")
    return value


def read(path, name):
    validate_directory(path)
    require(name in FILES, "QA_SMOKE_STATE_NAME_INVALID")
    with os.fdopen(os.open(path / name, os.O_RDONLY | os.O_NOFOLLOW |
                          os.O_NONBLOCK), "rb") as handle:
        info = os.fstat(handle.fileno())
        require(stat.S_ISREG(info.st_mode) and stat.S_IMODE(info.st_mode) == 0o600
                and info.st_uid == os.getuid() and info.st_nlink == 1
                and 0 < info.st_size <= MAX_BYTES, "QA_SMOKE_STATE_FILE_INVALID")
        raw = handle.read(MAX_BYTES + 1)
    require(0 < len(raw) <= MAX_BYTES, "QA_SMOKE_STATE_SIZE_INVALID")
    value = json.loads(raw)
    require(isinstance(value, dict), "QA_SMOKE_STATE_FORMAT_INVALID")
    return value


def remove(path, keep=()):
    validate_directory(path)
    require(set(keep) <= set(FILES), "QA_SMOKE_STATE_NAME_INVALID")
    # Only fixed filenames in this private directory. Never recurse.
    for name in FILES:
        if name not in keep:
            (path / name).unlink(missing_ok=True)
    # A kept record (an unrevoked proof) leaves its owner-only directory behind.
    if not any((path / name).exists() for name in keep):
        path.rmdir()
