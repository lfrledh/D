"""Pinned process audio files. Declarations never provide code paths."""
import hashlib
import os
from pathlib import Path
import stat
from urllib.parse import unquote, urlsplit
from uuid import UUID


def _path(value):
    uri = urlsplit(value)
    raw = unquote(uri.path, errors="strict")
    path = Path(raw)
    if (uri.scheme != "file" or uri.netloc or uri.query or uri.fragment or not path.is_absolute()
            or ".." in path.parts or str(path) != raw.rstrip("/") or path == Path("/")):
        raise ValueError("invalid grant location")
    return path


def with_access(run):
    def scoped(declaration, payload, emit):
        manifest = os.environ.get("D_AUDIO_ACCESS_MANIFEST")
        if not manifest:
            # Standalone numerical checks do not have a containing application.
            import sys
            if any(p.suffix == ".dengine" for p in Path(sys.executable).parents):
                raise ValueError("missing access manifest")
            return run(declaration, payload, emit)
        from d_audio_access import acquire_file_access
        roots = {_path(payload["model"]["directory"])}
        sources = payload["invocation"]["inputs"].get("sourceAudio", [])
        expected = ["input.wav"] if sources else []
        if len(sources) > 1:
            raise ValueError("invalid audio source count")
        task = _path(os.environ["D_AUDIO_TASK_URL"])
        requested = _path(payload["invocation"]["outputDirectory"])
        if (requested not in (task, task.parent) or len(task.name) != 73 or
                task.name[:37].lower() != str(UUID(payload["id"])) + "-"):
            raise ValueError("invalid output grant")
        UUID(task.name[37:])
        roots.add(task)
        with acquire_file_access(Path(manifest), run_id=payload["id"], allowed_paths=sorted(roots)):
            fd = os.open(task, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
            try:
                os.fchdir(fd)
                if Path.cwd() != task or os.listdir(fd) != expected:
                    raise ValueError("changed output grant")
            finally:
                os.close(fd)
            if sources:
                # This process owns only a decoded job packet, not the frozen request.
                # The adapter still verifies the original digest and sample geometry.
                sources[0]["audioSource"]["_0"]["url"] = (task / "input.wav").as_uri()
            return run(declaration, payload, emit)
    return scoped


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
    if os.environ.get("D_AUDIO_ACCESS_MANIFEST"):
        task = _path(os.environ["D_AUDIO_TASK_URL"])
        if here != task or _path(url) not in (task, task.parent) or task.name[:37].lower() != name + "-":
            raise ValueError("changed audio destination")
        return task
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
    if os.environ.get("D_AUDIO_ACCESS_MANIFEST"):
        if target != Path.cwd() or target != _path(os.environ["D_AUDIO_TASK_URL"]):
            raise ValueError("changed publication directory")
        task = "."
    else:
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
