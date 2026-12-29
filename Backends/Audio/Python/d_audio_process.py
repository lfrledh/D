"""Pinned process audio files. Declarations never provide code paths."""
import hashlib
import os
from pathlib import Path
import stat
from urllib.parse import unquote, urlsplit
from uuid import UUID


def local(value):
    uri = urlsplit(value)
    if uri.scheme != "file" or uri.netloc or uri.query or uri.fragment:
        raise ValueError("invalid location")
    path = Path(unquote(uri.path))
    if not path.is_absolute() or path.resolve(strict=True) != path:
        raise ValueError("non-canonical location")
    return path


def verify(root, items):
    for item in items:
        path = root / item["path"]
        if not path.is_relative_to(root) or path.resolve(strict=True) != path:
            raise ValueError("invalid model path")
        with open(path, "rb", opener=lambda name, flags: os.open(
                name, flags | os.O_NONBLOCK | os.O_NOFOLLOW)) as source:
            record = os.fstat(source.fileno())
            if not stat.S_ISREG(record.st_mode) or record.st_size != item["size"]:
                raise ValueError("invalid model file")
            if item.get("digestAlgorithm") == "gitBlobSHA1":
                digest = hashlib.sha1(f"blob {record.st_size}\0".encode())
            else:
                digest = hashlib.sha256()
            remaining = record.st_size
            while remaining:
                block = source.read(min(remaining, 1 << 20))
                if not block:
                    raise ValueError("incomplete model")
                digest.update(block)
                remaining -= len(block)
            if source.read(1) or digest.hexdigest() != item["sha256"]:
                raise ValueError("model hash mismatch")


def destination(url, job):
    name = str(UUID(job)).lower()
    output = urlsplit(url)
    here = Path.cwd()
    target = Path(unquote(output.path))
    if target == here:
        target = target / (name + "-" + str(UUID(bytes=os.urandom(16))))
    if (output.scheme != "file" or output.netloc or output.query or output.fragment or target.name != target.name.lower() or
            target.parent != here or
            target.name[:37] != name + "-" or len(target.name) != 73):
        raise ValueError("Invalid audio destination")
    UUID(target.name[37:])
    return target


def publish(target, raw):
    # Reject even an empty directory belonging to an earlier request.
    task = target.name
    os.mkdir(task, mode=0o700)
    parent = os.open(task, os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        os.mkdir("job", mode=0o700, dir_fd=parent)
        folder = os.open("job", os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=parent)
        try:
            with open("output.wav", "xb", opener=lambda name, flags: os.open(
                    name, flags | os.O_NOFOLLOW, 0o600, dir_fd=folder)) as handle:
                handle.write(raw)
                handle.flush()
                os.fsync(handle.fileno())
        finally:
            os.close(folder)
    finally:
        os.close(parent)
    return target / "job/output.wav"
