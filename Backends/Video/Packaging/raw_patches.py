"""Apply the reviewed raw media patches in a private engine staging tree."""
from __future__ import annotations

import hashlib
import io
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import tarfile
import tempfile

# Pin the ordered file lists, archive identifiers and patch digests together.
_MANIFESTS = {
    "h3": "bca4e02a9dee80eb03c5a26c90032923d6d84ccf15b9eff54794afeb51be89b1",
    "ltx": "ee99e6638b4d7ec894a84f24309f198e4df137dbf56bb7735aaf84c6c056be97",
}
_H3_ROOT = "antirez-h3.c-8974cc0"


def _checked(path: Path, digest: str) -> bytes:
    if path.is_symlink() or not path.is_file():
        raise ValueError(f"Expected regular file: {path}")
    data = path.read_bytes()
    if hashlib.sha256(data).hexdigest() != digest:
        raise ValueError(f"SHA-256 mismatch: {path}")
    return data


def _load(video: Path, name: str) -> tuple[dict, bytes]:
    base = video / "Adapters/Patches" / (name + "-raw")
    manifest = json.loads(_checked(base.with_suffix(".json"), _MANIFESTS[name]))
    return manifest, _checked(base.with_suffix(".patch"), manifest["patch_sha256"])


def _patched(source: bytes, hunks: list[bytes]) -> bytes:
    """Exact unified diff for existing text files. No offset search or fuzz."""
    lines = source.splitlines(keepends=True)
    result = []
    pos = index = 0
    while index < len(hunks):
        match = re.fullmatch(rb"@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@\n", hunks[index])
        if not match:
            raise ValueError("Invalid raw patch header")
        old, removed, new, added = map(int, match.groups(b"1"))
        start = old - int(removed != 0)
        if not pos <= start <= len(lines):
            raise ValueError("Invalid raw patch offset")
        result.extend(lines[pos:start])
        if len(result) != new - int(added != 0):
            raise ValueError("Invalid raw patch destination")
        pos = start
        index += 1
        while removed or added:
            if index == len(hunks) or hunks[index][:1] not in (b" ", b"-", b"+"):
                raise ValueError("Incomplete raw patch")
            op, data = hunks[index][:1], hunks[index][1:]
            if op != b"+":
                if not removed or pos >= len(lines) or lines[pos] != data:
                    raise ValueError("Raw patch context mismatch")
                pos += 1
                removed -= 1
            if op != b"-":
                if not added:
                    raise ValueError("Raw patch line count mismatch")
                result.append(data)
                added -= 1
            index += 1
    result.extend(lines[pos:])
    return b"".join(result)


def _target(root: Path, path: str) -> Path:
    if path.startswith("packages/"):
        prefix, separator, relative = path.partition("/src/")
        if not separator or prefix not in ("packages/ltx-core-mlx", "packages/ltx-pipelines-mlx"):
            raise ValueError("Invalid LTX patch path")
        path = relative
    target = root
    for part in path.split("/"):
        if part in ("", ".", ".."):
            raise ValueError("Unsafe raw patch path")
        target = target / part
        if target.is_symlink():
            raise ValueError(f"Symlink in raw patch target: {target}")
    if not target.is_file() or target.stat().st_nlink != 1:
        raise ValueError(f"Expected private regular source: {target}")
    return target


def _apply(root: Path, manifest: dict, patch: bytes) -> None:
    sections = re.split(rb"(?m)^--- a/", patch)
    if sections.pop(0) or len(sections) != len(manifest["files"]):
        raise ValueError("Unexpected raw patch file list")
    prepared = []
    for entry, section in zip(manifest["files"], sections):
        name = entry["path"]
        header = f"{name}\n+++ b/{name}\n".encode()
        if not section.startswith(header):
            raise ValueError(f"Unexpected raw patch path: {name}")
        path = _target(root, name)
        before = _checked(path, entry["before_sha256"])
        hunks = section[len(header):].splitlines(keepends=True)
        after = _patched(before, hunks)
        if hashlib.sha256(after).hexdigest() != entry["after_sha256"]:
            raise ValueError(f"Unexpected raw patch result: {name}")
        prepared.append((path, after, entry["after_sha256"]))

    # Verify the complete chain before modifying any staged source.
    for path, data, digest in prepared:
        temp = tempfile.NamedTemporaryFile(dir=path.parent, delete=False)
        try:
            with temp:
                temp.write(data)
                os.fchmod(temp.fileno(), stat.S_IMODE(path.stat().st_mode) & 0o777)
            os.replace(temp.name, path)
        finally:
            Path(temp.name).unlink(missing_ok=True)
        _checked(path, digest)


def apply_ltx(site: Path, video: Path) -> None:
    """Patch the staged site-packages after all three existing LTX patches."""
    if site.is_symlink() or not site.is_dir():
        raise ValueError("Expected staged site-packages directory")
    manifest, patch = _load(video, "ltx")
    expected = {}
    for name in manifest["apply_after"]:
        previous = json.loads((video / "Adapters/Patches" / name).read_bytes())
        if previous["commit"] != manifest["commit"]:
            raise ValueError("LTX patch commit mismatch")
        for entry in previous["files"]:
            key = entry["path"]
            if key in expected and expected[key] != entry["before_sha256"]:
                raise ValueError("LTX patch order mismatch")
            expected[key] = entry["after_sha256"]
    for key, digest in expected.items():
        _checked(_target(site, key), digest)
    _apply(site, manifest, patch)


def _extract_h3(data: bytes, root: Path) -> None:
    # Only directories and regular files from the pinned Git archive root.
    with tarfile.open(fileobj=io.BytesIO(data), mode="r:gz") as bundle:
        for member in bundle:
            parts = member.name.split("/")
            if (parts[0] != _H3_ROOT or any(p in ("", ".", "..") for p in parts)
                    or not (member.isdir() or member.isfile())):
                raise ValueError(f"Unsafe H3 archive member: {member.name}")
            path = root.joinpath(*parts[1:])
            if member.isdir():
                path.mkdir(exist_ok=True)
            else:
                with bundle.extractfile(member) as src, path.open("xb") as dst:
                    dst.write(src.read())


def build_h3(archive: Path, video: Path, output: Path) -> None:
    """Build only the vendor h3 target. Publish by an exclusive same-volume link."""
    if output.parent.is_symlink() or not output.parent.is_dir() or os.path.lexists(output):
        raise ValueError("Expected a new H3 output in an existing staging directory")
    manifest, patch = _load(video, "h3")
    data = _checked(archive, manifest["archive_sha256"])
    with tempfile.TemporaryDirectory(prefix=".h3-", dir=output.parent.resolve(strict=True)) as scratch:
        root = Path(scratch)
        _extract_h3(data, root)
        _apply(root, manifest, patch)
        env = {"PATH": "/usr/bin:/bin", "HOME": scratch, "TMPDIR": scratch,
               "CLANG_MODULE_CACHE_PATH": str(root / "ModuleCache")}
        for key in ("DEVELOPER_DIR", "SDKROOT", "MACOSX_DEPLOYMENT_TARGET"):
            if key in os.environ:
                env[key] = os.environ[key]
        subprocess.run(["/usr/bin/make", "h3"], cwd=root, env=env,
                       stdin=subprocess.DEVNULL, check=True)
        binary = root / "h3"
        if (binary.is_symlink() or not binary.is_file() or not binary.stat().st_size
                or not os.access(binary, os.X_OK)):
            raise ValueError("Missing executable from make h3")
        os.link(binary, output)
