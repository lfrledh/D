#!/usr/bin/env python3
"""Build one isolated, fully packaged D Development.app from pinned local inputs.

Packaging success is not runtime, GUI, notarization, or model verification.
"""

from __future__ import annotations

import argparse
import ast
import copy
import email.parser
import errno
import hashlib
import fcntl
import json
import importlib.util
import plistlib
import os
from pathlib import Path
import re
import shutil
import signal
import stat
import subprocess
import sys
import time
import tempfile
from typing import Any


SCHEMA_VERSION = 1
REPORT_VERSION = 1
DEFAULT_PRODUCT_NAME = "D"
REQUIRED_CONFIG = (
    "developerDirectory",
    "signingConfig",
    "signingIdentity",
    "pythonRoot",
    "sa3SitePackages",
    "mrt2SitePackages",
    "videoSitePackages",
    "tokenizerDirectory",
    "sourcePackagesTemplate",
)
ENGINE_NAMES = ("AudioEngine.dengine", "MRT2MusicEngine.dengine", "VideoEngine.dengine")
SUPERVISOR_ENVIRONMENT_KEY = "D_BUILD_DEVELOPMENT_SUPERVISOR_PID"
GROUP_TERM_GRACE_SECONDS = 1.0
GROUP_KILL_GRACE_SECONDS = 1.0
SOURCE_SNAPSHOT_MAXIMUM_FILES = 20_000
SOURCE_SNAPSHOT_MAXIMUM_BYTES = 1024 * 1024 * 1024
NETWORK_RESTRICTING_ENVIRONMENT = {
    "GIT_CONFIG_NOSYSTEM": "1",
    "GIT_CONFIG_GLOBAL": "/dev/null",
    "GIT_TERMINAL_PROMPT": "0",
    "GIT_ASKPASS": "/usr/bin/false",
    "SSH_ASKPASS": "/usr/bin/false",
}


class BuildError(Exception):
    """An input, orchestration, checkpoint, or report failure."""


class StageError(BuildError):
    """A child stage failed after its record was completed."""


class Cancelled(BuildError):
    """The user interrupted the active stage."""


def _safe_message(stream: Any, value: dict[str, Any]) -> bool:
    if stream is None:
        return False
    try:
        stream.write(json.dumps(value, ensure_ascii=False, sort_keys=True) + "\n")
        stream.flush()
    except (AttributeError, BrokenPipeError, OSError, UnicodeError, ValueError):
        try:
            descriptor = stream.fileno()
            replacement = os.open(os.devnull, os.O_WRONLY)
            try:
                os.dup2(replacement, descriptor)
            finally:
                os.close(replacement)
        except (OSError, ValueError):
            pass
        return False
    return True


def _sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for block in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def _read_json(path: Path, label: str) -> Any:
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except (OSError, UnicodeError, json.JSONDecodeError) as error:
        raise BuildError(f"{label} is unreadable or malformed: {path}: {error}") from error


def _absolute(value: str, label: str) -> Path:
    if not value or "\x00" in value:
        raise BuildError(f"{label} must be a non-empty path")
    path = Path(value)
    if not path.is_absolute():
        raise BuildError(f"{label} must be absolute: {path}")
    return Path(os.path.normpath(path))


def _regular(path: Path, label: str, *, executable: bool = False) -> None:
    try:
        info = path.lstat()
    except OSError as error:
        raise BuildError(f"{label} is missing or unreadable: {path}") from error
    if not stat.S_ISREG(info.st_mode):
        raise BuildError(f"{label} must be a regular non-symlink file: {path}")
    if executable and not info.st_mode & 0o111:
        raise BuildError(f"{label} must be executable: {path}")


def _directory(path: Path, label: str) -> None:
    try:
        info = path.lstat()
    except OSError as error:
        raise BuildError(f"{label} is missing or unreadable: {path}") from error
    if not stat.S_ISDIR(info.st_mode):
        raise BuildError(f"{label} must be a regular non-symlink directory: {path}")


def _reject_symlink_ancestors(path: Path, label: str) -> None:
    current = path
    while current != current.parent:
        if os.path.lexists(current) and current.is_symlink():
            raise BuildError(f"{label} has a symbolic-link path component: {current}")
        current = current.parent


def _same_or_inside(candidate: Path, root: Path) -> bool:
    try:
        candidate.relative_to(root)
        return True
    except ValueError:
        return False


def _overlap(left: Path, right: Path) -> bool:
    left_resolved = left.resolve(strict=False)
    right_resolved = right.resolve(strict=False)
    return _same_or_inside(left_resolved, right_resolved) or _same_or_inside(right_resolved, left_resolved)


def _command_bytes(argv: list[str], environment: dict[str, str], label: str) -> bytes:
    process: subprocess.Popen[str] | None = None
    try:
        process = subprocess.Popen(
            argv,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=environment,
            start_new_session=True,
        )
        try:
            stdout, stderr = process.communicate(timeout=15)
        except subprocess.TimeoutExpired as error:
            cleanup = _drain_owned_group(process, terminate_leader=True)
            for pipe in (process.stdout, process.stderr):
                if pipe is not None:
                    pipe.close()
            raise BuildError(f"{label} timed out; cleanupIncomplete={cleanup['cleanupIncomplete']}") from error
        cleanup = _drain_owned_group(process, terminate_leader=False)
        if cleanup["leftoverDetected"] or cleanup["cleanupIncomplete"]:
            raise BuildError(
                f"{label} left processes in its owned group; "
                f"cleanupIncomplete={cleanup['cleanupIncomplete']}"
            )
    except (KeyboardInterrupt, Cancelled) as error:
        if process is not None:
            cleanup = _drain_owned_group(process, terminate_leader=True)
            for pipe in (process.stdout, process.stderr):
                if pipe is not None:
                    pipe.close()
            if cleanup["cleanupIncomplete"]:
                raise Cancelled(f"cancelled while attempting to {label}; cleanupIncomplete=true") from error
        raise Cancelled(f"cancelled while attempting to {label}") from error
    except (OSError, UnicodeError) as error:
        raise BuildError(f"{label} could not run: {error}") from error
    if process.returncode != 0:
        detail = (stderr or stdout).decode("utf-8", errors="replace").strip()
        raise BuildError(f"{label} exited {process.returncode}: {detail[:500]}")
    return stdout


def _command_output(argv: list[str], environment: dict[str, str], label: str) -> str:
    return _command_bytes(argv, environment, label).decode("utf-8", errors="strict").strip()


def _load_config(path: Path) -> tuple[dict[str, str], str]:
    _regular(path, "config")
    value = _read_json(path, "config")
    if not isinstance(value, dict):
        raise BuildError("config root must be an object")
    if type(value.get("schemaVersion")) is not int or value.get("schemaVersion") != SCHEMA_VERSION:
        raise BuildError(f"config schemaVersion must be integer {SCHEMA_VERSION}")
    allowed = {"schemaVersion", *REQUIRED_CONFIG}
    unknown = sorted(set(value) - allowed)
    missing = sorted(allowed - set(value))
    if unknown or missing:
        raise BuildError(f"config fields differ from schema; missing={missing}, unknown={unknown}")
    result: dict[str, str] = {}
    for key in REQUIRED_CONFIG:
        item = value[key]
        if not isinstance(item, str) or not item:
            raise BuildError(f"config {key} must be a non-empty string")
        result[key] = item
    if re.fullmatch(r"[0-9A-Fa-f]{40}", result["signingIdentity"]) is None:
        raise BuildError("config signingIdentity must be an existing 40-character certificate fingerprint")
    return result, _sha256(path)


def _literal_constants(path: Path, names: set[str]) -> dict[str, Any]:
    _regular(path, "packaging API reference")
    try:
        module = ast.parse(path.read_text(encoding="utf-8"), filename=str(path))
    except (OSError, UnicodeError, SyntaxError) as error:
        raise BuildError(f"packaging API reference is unreadable: {path}: {error}") from error
    result: dict[str, Any] = {}
    for node in module.body:
        if not isinstance(node, (ast.Assign, ast.AnnAssign)):
            continue
        targets = node.targets if isinstance(node, ast.Assign) else [node.target]
        value_node = node.value
        if value_node is None:
            continue
        for target in targets:
            if isinstance(target, ast.Name) and target.id in names:
                try:
                    result[target.id] = ast.literal_eval(value_node)
                except (ValueError, TypeError, SyntaxError) as error:
                    raise BuildError(f"packaging constant {target.id} is not literal in {path}") from error
    missing = sorted(names - set(result))
    if missing:
        raise BuildError(f"packaging API reference lacks constants {missing}: {path}")
    return result


def _validate_plain_tree(root: Path, label: str, *, stdlib: bool = False) -> None:
    _directory(root, label)
    for current, directories, files in os.walk(root, followlinks=False):
        current_path = Path(current)
        relative_current = current_path.relative_to(root)
        if stdlib:
            directories[:] = [
                name for name in directories
                if name not in {"site-packages", "__pycache__", ".git"}
            ]
        for name in directories + files:
            relative = relative_current / name
            if stdlib and (name == ".DS_Store" or relative.suffix in {".pyc", ".pyo"}):
                continue
            path = current_path / name
            try:
                info = path.lstat()
            except OSError as error:
                raise BuildError(f"{label} entry is unreadable: {path}: {error}") from error
            if not (stat.S_ISDIR(info.st_mode) or stat.S_ISREG(info.st_mode)):
                raise BuildError(f"{label} contains a link or special file: {path}")


def _metadata_identity(path: Path, label: str) -> tuple[str, str]:
    metadata = path / "METADATA"
    _regular(metadata, f"{label} METADATA")
    try:
        parsed = email.parser.Parser().parsestr(metadata.read_text(encoding="utf-8"))
    except (OSError, UnicodeError) as error:
        raise BuildError(f"{label} METADATA is unreadable: {error}") from error
    name, version = parsed.get("Name"), parsed.get("Version")
    if not name or not version:
        raise BuildError(f"{label} METADATA lacks Name or Version")
    return name, version


def _normalized_distribution(value: str) -> str:
    return re.sub(r"[-_.]+", "-", value).lower()


def _validate_packaging_inputs(paths: dict[str, Path], source_root: Path) -> None:
    audio_packaging = source_root / "Backends/Audio/Packaging"
    video_packaging = source_root / "Backends/Video/Packaging"
    audio_api = _literal_constants(
        audio_packaging / "prepare_engine.py", {"REQUIRED_PACKAGES", "REQUIRED_DISTRIBUTIONS"},
    )
    mrt_api = _literal_constants(
        audio_packaging / "prepare_mrt2_engine.py", {"DISTRIBUTIONS", "PACKAGES", "PROVIDERS", "MODULE"},
    )
    video_api = _literal_constants(
        video_packaging / "prepare_video_engine.py",
        {
            "TOKENIZER_DIGESTS", "REQUIRED_DISTRIBUTIONS", "REQUIRED_PACKAGES",
            "VIDEO_SCRIPTS", "MODEL_DECLARATION", "TOKENIZERS_LICENSE_SHA256",
        },
    )

    interpreter = paths["pythonRoot"] / "bin/python3.12"
    stdlib = paths["pythonRoot"] / "lib/python3.12"
    _regular(interpreter, "packaged Python 3.12 interpreter", executable=True)
    _regular(stdlib / "LICENSE.txt", "packaged Python stdlib license")
    _regular(stdlib / "encodings/__init__.py", "packaged Python encodings module")
    _validate_plain_tree(stdlib, "packaged Python stdlib", stdlib=True)

    sa3 = paths["sa3SitePackages"]
    _validate_plain_tree(sa3, "SA3 site-packages")
    sa3_entries = list(sa3.iterdir())
    for name in audio_api["REQUIRED_PACKAGES"]:
        _directory(sa3 / name, f"SA3 package {name}")
    for name in audio_api["REQUIRED_DISTRIBUTIONS"]:
        normalized = name.replace("_", "-")
        matches = [
            entry for entry in sa3_entries
            if entry.name.endswith(".dist-info")
            and (entry.name.startswith(name + "-") or entry.name.startswith(normalized + "-"))
            and entry.is_dir() and not entry.is_symlink()
        ]
        if not matches:
            raise BuildError(f"SA3 site-packages lacks distribution metadata for {name}")
    sa3_packages = set(audio_api["REQUIRED_PACKAGES"])
    sa3_distributions = set(audio_api["REQUIRED_DISTRIBUTIONS"])
    for entry in sa3_entries:
        permitted = (
            entry.name in sa3_packages
            or entry.name == "mlx_metal"
            or entry.name.endswith(".libs") and entry.name[:-5] in sa3_packages
            or entry.name in {"pip", "_distutils_hack", "distutils-precedence.pth"}
            or entry.name.startswith("pip-") and entry.name.endswith(".dist-info")
            or entry.name.startswith("setuptools")
            or any(
                entry.name.endswith(".dist-info")
                and (
                    entry.name.startswith(name + "-")
                    or entry.name.startswith(name.replace("_", "-") + "-")
                )
                for name in sa3_distributions
            )
        )
        if not permitted:
            raise BuildError(f"SA3 site-packages contains an unapproved component: {entry.name}")
        if (
            entry.name == "mlx_metal"
            or entry.name.endswith(".libs") and entry.name[:-5] in sa3_packages
        ) and (entry.is_symlink() or not entry.is_dir()):
            raise BuildError(f"SA3 native component must be a regular directory: {entry.name}")

    mrt = paths["mrt2SitePackages"]
    _validate_plain_tree(mrt, "MRT2 site-packages")
    for name in mrt_api["PACKAGES"]:
        _directory(mrt / name, f"MRT2 package {name}")
    for name, version in mrt_api["DISTRIBUTIONS"].items():
        distribution = mrt / f"{name}-{version}.dist-info"
        _directory(distribution, f"MRT2 distribution {name}")
        actual_name, actual_version = _metadata_identity(distribution, f"MRT2 distribution {name}")
        if actual_name.replace("-", "_").lower() != name or actual_version != version:
            raise BuildError(f"MRT2 distribution identity mismatch for {name}")
    for name in (*mrt_api["PACKAGES"], "mlx_metal"):
        candidates = (mrt / f"{name}.libs",) if name != "mlx_metal" else (mrt / name,)
        for candidate in candidates:
            if os.path.lexists(candidate):
                _directory(candidate, f"MRT2 native component {candidate.name}")

    video = paths["videoSitePackages"]
    _validate_plain_tree(video, "video site-packages")
    video_entries = list(video.iterdir())
    for name in video_api["REQUIRED_PACKAGES"]:
        _directory(video / name, f"video package {name}")
        native = video / f"{name}.libs"
        if os.path.lexists(native):
            _directory(native, f"video native component {native.name}")
    optional_metal = video / "mlx_metal"
    if os.path.lexists(optional_metal):
        _directory(optional_metal, "video package mlx_metal")
    for name, version in video_api["REQUIRED_DISTRIBUTIONS"].items():
        matches: list[Path] = []
        for entry in video_entries:
            if not entry.name.endswith(".dist-info") or entry.is_symlink() or not entry.is_dir():
                continue
            actual_name, actual_version = _metadata_identity(entry, f"video distribution {entry.name}")
            if _normalized_distribution(actual_name) == _normalized_distribution(name):
                if actual_version != version:
                    raise BuildError(f"video distribution {name} must be {version}, found {actual_version}")
                matches.append(entry)
        if len(matches) != 1:
            raise BuildError(f"video site-packages must contain exactly one {name} {version} distribution")
        licenses = [
            item for item in matches[0].rglob("*")
            if item.is_file() and not item.is_symlink()
            and item.name.lower().startswith(("license", "copying", "notice"))
        ]
        if not licenses:
            bundled_license = video_packaging / "Licenses/tokenizers-0.22.2-LICENSE.txt"
            tokenizers_exception = (
                name == "tokenizers"
                and version == "0.22.2"
                and not bundled_license.is_symlink()
                and bundled_license.is_file()
                and _sha256(bundled_license) == video_api["TOKENIZERS_LICENSE_SHA256"]
            )
            if not tokenizers_exception:
                raise BuildError(f"video distribution {name} lacks license material")

    tokenizer_digests = video_api["TOKENIZER_DIGESTS"]
    if not isinstance(tokenizer_digests, dict) or not tokenizer_digests:
        raise BuildError("video tokenizer digest contract is invalid")
    for name, expected in tokenizer_digests.items():
        path = paths["tokenizerDirectory"] / name
        _regular(path, f"tokenizer file {name}")
        if not isinstance(expected, str) or _sha256(path) != expected:
            raise BuildError(f"tokenizer file differs from the pinned revision: {name}")

    music_module = source_root / "Engines/mlx.audio.mrt2/Python"
    _validate_plain_tree(music_module, "music module")
    for name in mrt_api["MODULE"]:
        _regular(music_module / name, f"music provider {name}")
    audio_provider = source_root / "Backends/Audio/Python"
    _validate_plain_tree(audio_provider, "audio provider source")
    for name in {
        "d_audio_contract.py", *mrt_api["PROVIDERS"],
    }:
        _regular(audio_provider / name, f"audio provider {name}")
    module = source_root / "Engines/mlx.audio.sa3/Python"
    _validate_plain_tree(module, "audio diffusion module")
    for name in ("d_audio_backend.py", "d_audio_sa3.py"):
        _regular(module / name, f"audio diffusion provider {name}")
    _validate_plain_tree(source_root / "Vendor/stable-audio3-mlx", "SA3 vendor")
    _validate_plain_tree(source_root / "Backends/Audio/MRT2Vendor", "MRT2 vendor")
    audio_models = source_root / "Backends/Audio/Models"
    _validate_plain_tree(audio_models, "audio model declarations")
    _regular(audio_models / "mrt2-small.json", "MRT2 model declaration")
    video_root = source_root / "Engines/mlx.video.wan21"
    _validate_plain_tree(video_root / "Python", "video provider source")
    for name in video_api["VIDEO_SCRIPTS"]:
        _regular(video_root / "Python" / name, f"video provider {name}")
    _validate_plain_tree(video_root / "Vendor/wan21", "Wan video vendor")
    declaration = video_root / "Models" / video_api["MODEL_DECLARATION"]
    _regular(declaration, "video model declaration")
    expected_declaration = {
        "schemaVersion": 1,
        "repository": "Wan-AI/Wan2.1-T2V-1.3B",
        "revision": "37ec512624d61f7aa208f7ea8140a131f93afc9a",
        "profile": "wan21-t2v-1.3b-bf16-v1",
        "precision": {
            "text": "BF16",
            "diffusion": "BF16 with original FP32 time/head/modulation/norm tensors",
            "vae": "F32",
        },
    }
    if _read_json(declaration, "video model declaration") != expected_declaration:
        raise BuildError("video model declaration differs from the fixed Wan2.1 profile")


def _package_lock(source_root: Path) -> tuple[Path, list[tuple[str, str]]]:
    path = source_root / "D.xcworkspace/xcshareddata/swiftpm/Package.resolved"
    _regular(path, "workspace Package.resolved")
    value = _read_json(path, "workspace Package.resolved")
    if not isinstance(value, dict) or not isinstance(value.get("pins"), list):
        raise BuildError("workspace Package.resolved has invalid structure")
    pins: list[tuple[str, str]] = []
    for item in value["pins"]:
        if not isinstance(item, dict) or not isinstance(item.get("identity"), str):
            raise BuildError("workspace Package.resolved contains an invalid pin")
        state = item.get("state")
        revision = state.get("revision") if isinstance(state, dict) else None
        if not isinstance(revision, str) or re.fullmatch(r"[0-9A-Fa-f]{40}", revision) is None:
            raise BuildError(f"workspace Package.resolved pin lacks a fixed revision: {item.get('identity')}")
        pins.append((item["identity"], revision.lower()))
    if not pins or len({identity.casefold() for identity, _revision in pins}) != len(pins):
        raise BuildError("workspace Package.resolved pins are empty or duplicated")
    return path, pins


def _validate_copy_tree(root: Path, label: str) -> None:
    """Reject special files and links that cannot remain internal after copying."""
    _directory(root, label)
    resolved_root = root.resolve(strict=True)
    for current, directories, files in os.walk(root, followlinks=False):
        current_path = Path(current)
        for name in directories + files:
            path = current_path / name
            try:
                info = path.lstat()
            except OSError as error:
                raise BuildError(f"{label} entry is unreadable: {path}: {error}") from error
            if stat.S_ISLNK(info.st_mode):
                try:
                    target = os.readlink(path)
                    if os.path.isabs(target):
                        raise BuildError(f"{label} contains an absolute symbolic link: {path}")
                    resolved = path.resolve(strict=True)
                except (OSError, RuntimeError) as error:
                    raise BuildError(f"{label} contains a broken symbolic link: {path}: {error}") from error
                if not _same_or_inside(resolved, resolved_root):
                    raise BuildError(f"{label} symbolic link escapes its root: {path}")
            elif not (stat.S_ISDIR(info.st_mode) or stat.S_ISREG(info.st_mode)):
                raise BuildError(f"{label} contains a special file: {path}")


def _git_storage_path(checkout: Path, value: str, label: str) -> Path:
    if not value or "\x00" in value:
        raise BuildError(f"{label} returned an invalid path")
    supplied = Path(value)
    path = supplied if supplied.is_absolute() else checkout / supplied
    try:
        return path.resolve(strict=True)
    except (OSError, RuntimeError) as error:
        raise BuildError(f"{label} path cannot be resolved: {path}: {error}") from error


def _validate_git_storage(
    checkout: Path,
    template: Path,
    git: Path,
    environment: dict[str, str],
    label: str,
) -> None:
    dot_git = checkout / ".git"
    _directory(dot_git, f"{label} .git")
    resolved_dot_git = dot_git.resolve(strict=True)
    for argument, storage_label in (("--git-dir", "git-dir"), ("--git-common-dir", "git-common-dir")):
        value = _command_output(
            [str(git), "-C", str(checkout), "rev-parse", argument],
            environment,
            f"read {label} {storage_label}",
        )
        resolved = _git_storage_path(checkout, value, f"{label} {storage_label}")
        if not _same_or_inside(resolved, resolved_dot_git):
            raise BuildError(f"{label} {storage_label} escapes its private .git directory: {resolved}")

    alternates = resolved_dot_git / "objects/info/alternates"
    if os.path.lexists(alternates):
        _regular(alternates, f"{label} object alternates")
        try:
            lines = alternates.read_text(encoding="utf-8").splitlines()
        except (OSError, UnicodeError) as error:
            raise BuildError(f"{label} object alternates are unreadable: {error}") from error
        if not lines:
            raise BuildError(f"{label} object alternates file is empty")
        template_root = template.resolve(strict=True)
        for line in lines:
            if not line or "\x00" in line:
                raise BuildError(f"{label} object alternates contain an invalid path")
            candidate = Path(line)
            if not candidate.is_absolute():
                # Git resolves relative alternates from the object database,
                # not from objects/info where the alternates file lives.
                candidate = resolved_dot_git / "objects" / candidate
            try:
                resolved = candidate.resolve(strict=True)
            except (OSError, RuntimeError) as error:
                raise BuildError(f"{label} object alternate is broken: {candidate}: {error}") from error
            if not _same_or_inside(resolved, template_root):
                raise BuildError(f"{label} object alternate escapes SourcePackages: {resolved}")


def _verify_checkouts(
    template: Path,
    pins: list[tuple[str, str]],
    git: Path,
    environment: dict[str, str],
    label: str,
) -> dict[str, str]:
    checkouts = template / "checkouts"
    _directory(checkouts, f"{label} checkouts")
    actual: dict[str, Path] = {}
    try:
        entries = list(checkouts.iterdir())
    except OSError as error:
        raise BuildError(f"{label} checkouts are unreadable: {error}") from error
    for entry in entries:
        if entry.name.casefold() in actual:
            raise BuildError(f"{label} has case-fold duplicate checkout: {entry.name}")
        actual[entry.name.casefold()] = entry
    expected_names = {identity.casefold() for identity, _revision in pins}
    if set(actual) != expected_names:
        unexpected = sorted(entry.name for key, entry in actual.items() if key not in expected_names)
        raise BuildError(f"{label} contains unlocked checkouts: {unexpected}")
    revisions: dict[str, str] = {}
    for identity, expected in pins:
        checkout = actual.get(identity.casefold())
        if checkout is None:
            raise BuildError(f"{label} lacks locked checkout: {identity}")
        _directory(checkout, f"{label} checkout {identity}")
        _validate_git_storage(checkout, template, git, environment, f"{label} checkout {identity}")
        observed = _command_output(
            [str(git), "-C", str(checkout), "rev-parse", "HEAD"],
            environment,
            f"read {label} checkout revision for {identity}",
        ).lower()
        if observed != expected:
            raise BuildError(f"{label} checkout {identity} is {observed}, expected {expected}")
        dirty = _command_bytes(
            [str(git), "-C", str(checkout), "status", "--porcelain=v1", "-z", "--untracked-files=all"],
            environment,
            f"read {label} checkout cleanliness for {identity}",
        )
        if dirty:
            raise BuildError(f"{label} checkout {identity} is not clean")
        revisions[identity] = observed
    return revisions


def _nul_paths(value: bytes, label: str) -> list[bytes]:
    if value and not value.endswith(b"\0"):
        raise BuildError(f"{label} did not return a NUL-terminated path list")
    paths = value.split(b"\0")[:-1] if value else []
    if len(paths) > SOURCE_SNAPSHOT_MAXIMUM_FILES:
        raise BuildError(f"{label} exceeds the {SOURCE_SNAPSHOT_MAXIMUM_FILES} file limit")
    if any(not path for path in paths):
        raise BuildError(f"{label} returned an empty path")
    return paths


def _content_snapshot(source_root: Path, raw_paths: list[bytes], label: str) -> dict[str, Any]:
    digest = hashlib.sha256()
    total = 0
    for raw in sorted(raw_paths):
        relative_text = os.fsdecode(raw)
        relative = Path(relative_text)
        if relative.is_absolute() or not relative.parts or any(part in {"", ".", ".."} for part in relative.parts):
            raise BuildError(f"{label} returned an unsafe source path: {relative_text!r}")
        path = source_root / relative
        current = source_root
        for part in relative.parts[:-1]:
            current /= part
            if current.is_symlink():
                raise BuildError(f"{label} path traverses a source symlink: {relative_text!r}")
        digest.update(len(raw).to_bytes(8, "big"))
        digest.update(raw)
        if not os.path.lexists(path):
            digest.update(b"D")
            continue
        try:
            info = path.lstat()
        except OSError as error:
            raise BuildError(f"{label} source path is unreadable: {path}: {error}") from error
        digest.update(stat.S_IMODE(info.st_mode).to_bytes(4, "big"))
        if stat.S_ISLNK(info.st_mode):
            payload = os.fsencode(os.readlink(path))
            digest.update(b"L")
            digest.update(len(payload).to_bytes(8, "big"))
            digest.update(payload)
            total += len(payload)
        elif stat.S_ISREG(info.st_mode):
            digest.update(b"F")
            with path.open("rb") as handle:
                for block in iter(lambda: handle.read(1024 * 1024), b""):
                    total += len(block)
                    if total > SOURCE_SNAPSHOT_MAXIMUM_BYTES:
                        raise BuildError(
                            f"{label} exceeds the {SOURCE_SNAPSHOT_MAXIMUM_BYTES} byte limit"
                        )
                    digest.update(block)
        else:
            raise BuildError(f"{label} source path is not a regular file or symlink: {path}")
    return {"sha256": digest.hexdigest(), "fileCount": len(raw_paths), "contentBytes": total}


def _source_snapshot(
    source_root: Path,
    git: Path,
    environment: dict[str, str],
) -> tuple[dict[str, Any], list[str]]:
    prefix = [str(git), "-C", str(source_root)]
    status = _command_bytes(
        [*prefix, "status", "--porcelain=v1", "-z", "--untracked-files=all"],
        environment,
        "read source status",
    )
    index = _command_bytes(
        [*prefix, "ls-files", "-s", "-z"], environment, "read source index",
    )
    changed_raw = _command_bytes(
        [*prefix, "diff", "--name-only", "-z", "--no-ext-diff"],
        environment,
        "read changed tracked paths",
    )
    untracked_raw = _command_bytes(
        [*prefix, "ls-files", "--others", "--exclude-standard", "-z"],
        environment,
        "read untracked source paths",
    )
    changed = _nul_paths(changed_raw, "changed tracked paths")
    untracked = _nul_paths(untracked_raw, "untracked source paths")
    working = _content_snapshot(source_root, changed, "changed tracked content")
    snapshot = {
        "statusSha256": hashlib.sha256(status).hexdigest(),
        "indexSha256": hashlib.sha256(index).hexdigest(),
        "workingDiffSha256": working["sha256"],
        "workingTracked": working,
        "untracked": _content_snapshot(source_root, untracked, "untracked content"),
    }
    display = [os.fsdecode(item) for item in status.split(b"\0") if item]
    return snapshot, display


def _stat_identity(path: Path) -> dict[str, int]:
    info = path.lstat()
    return {
        "device": info.st_dev,
        "inode": info.st_ino,
        "mode": stat.S_IMODE(info.st_mode),
        "size": info.st_size,
        "mtimeNs": info.st_mtime_ns,
        "ctimeNs": info.st_ctime_ns,
    }


def _protected_snapshot(paths: dict[str, Path], lock_path: Path) -> dict[str, Any]:
    return {
        "files": {
            "config": _sha256(paths["config"]),
            "signingConfig": _sha256(paths["signingConfig"]),
            "packageResolved": _sha256(lock_path),
        },
        "roots": {
            key: _stat_identity(paths[key])
            for key in (
                "pythonRoot", "sa3SitePackages", "mrt2SitePackages",
                "videoSitePackages", "tokenizerDirectory", "sourcePackagesTemplate",
            )
        },
    }


def _preflight(config_path: Path, run_root: Path) -> dict[str, Any]:
    if sys.version_info[:2] != (3, 12):
        raise BuildError(f"Python 3.12 is required, found {sys.version.split()[0]}")
    _reject_symlink_ancestors(config_path, "config")
    config, config_digest = _load_config(config_path)
    source_root = Path(__file__).resolve().parents[1]
    paths: dict[str, Path] = {"config": config_path, "sourceRoot": source_root}
    for key in REQUIRED_CONFIG:
        if key != "signingIdentity":
            paths[key] = _absolute(config[key], f"config {key}")

    _directory(paths["developerDirectory"], "developerDirectory")
    _regular(paths["signingConfig"], "signingConfig")
    for key in (
        "pythonRoot", "sa3SitePackages", "mrt2SitePackages", "videoSitePackages",
        "tokenizerDirectory", "sourcePackagesTemplate",
    ):
        _directory(paths[key], key)
    for key, path in paths.items():
        if key != "sourceRoot":
            _reject_symlink_ancestors(path, key)

    if os.path.lexists(run_root):
        raise BuildError(f"run-root already exists; refusing to overwrite or clean: {run_root}")
    parent = run_root.parent
    _directory(parent, "run-root parent")
    _reject_symlink_ancestors(parent, "run-root parent")
    for key, path in paths.items():
        if _overlap(run_root, path):
            raise BuildError(f"run-root overlaps {key}: {path}")

    scripts = {
        "build-local": source_root / "scripts/build-local.sh",
        "package-audio": source_root / "Backends/Audio/Packaging/package_audio_app.py",
        "prepare-video": source_root / "Backends/Video/Packaging/prepare_video_engine.py",
        "package-video": source_root / "Backends/Video/Packaging/package_video_app.py",
    }
    for label, path in scripts.items():
        _regular(path, label, executable=label == "build-local")
    _directory(source_root / "Engines/mlx.video.wan21", "video source root")
    _directory(source_root / "Backends/Audio/Python", "audio provider source")
    _validate_packaging_inputs(paths, source_root)

    tools = {
        "git": paths["developerDirectory"] / "usr/bin/git",
        "xcodebuild": paths["developerDirectory"] / "usr/bin/xcodebuild",
        "bash": Path("/bin/bash"),
        "codesign": Path("/usr/bin/codesign"),
        "python": Path(sys.executable).resolve(strict=True),
    }
    for label, path in tools.items():
        _regular(path, label, executable=True)

    environment = os.environ.copy()
    environment.update(NETWORK_RESTRICTING_ENVIRONMENT)
    lock_path, pins = _package_lock(source_root)
    _validate_copy_tree(paths["sourcePackagesTemplate"], "sourcePackagesTemplate")
    checkout_revisions = _verify_checkouts(
        paths["sourcePackagesTemplate"], pins, tools["git"], environment, "sourcePackagesTemplate",
    )
    source_head = _command_output(
        [str(tools["git"]), "-C", str(source_root), "rev-parse", "HEAD"], environment, "read source HEAD",
    )
    if re.fullmatch(r"[0-9A-Fa-f]{40}", source_head) is None:
        raise BuildError(f"source HEAD is not a full commit identifier: {source_head}")
    source_snapshot, source_changes = _source_snapshot(source_root, tools["git"], environment)
    versions = {
        "python": sys.version.split()[0],
        "git": _command_output([str(tools["git"]), "--version"], environment, "read Git version"),
        "xcodebuild": _command_output([str(tools["xcodebuild"]), "-version"], environment, "read Xcode version"),
    }
    return {
        "config": config,
        "configDigest": config_digest,
        "paths": paths,
        "scripts": scripts,
        "tools": tools,
        "environment": environment,
        "lockPath": lock_path,
        "pins": pins,
        "checkoutRevisions": checkout_revisions,
        "sourceHead": source_head.lower(),
        "sourceChanges": source_changes,
        "sourceSnapshot": source_snapshot,
        "toolVersions": versions,
    }


def _group_exists(group: int) -> bool:
    try:
        os.killpg(group, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    return True


def _wait_for_group_exit(group: int, seconds: float, process: subprocess.Popen[Any]) -> bool:
    deadline = time.monotonic() + seconds
    while _group_exists(group):
        process.poll()
        if time.monotonic() >= deadline:
            return False
        time.sleep(0.02)
    return True


def _drain_owned_group(process: subprocess.Popen[Any], *, terminate_leader: bool) -> dict[str, Any]:
    """Drain only the session/process group created for this known child."""
    previous: dict[int, Any] = {}
    for number in (signal.SIGINT, signal.SIGTERM):
        try:
            previous[number] = signal.getsignal(number)
            signal.signal(number, signal.SIG_IGN)
        except ValueError:
            pass

    group = process.pid
    leader_was_running = process.poll() is None
    leftover = not leader_was_running and _group_exists(group)
    sent: int | None = None
    incomplete = False
    error: str | None = None
    try:
        if (terminate_leader or leftover) and _group_exists(group):
            try:
                os.killpg(group, signal.SIGTERM)
                sent = signal.SIGTERM
            except ProcessLookupError:
                pass
            except PermissionError as signal_error:
                incomplete = True
                error = f"TERM refused for owned group {group}: {signal_error}"
            if not incomplete and not _wait_for_group_exit(group, GROUP_TERM_GRACE_SECONDS, process):
                try:
                    os.killpg(group, signal.SIGKILL)
                    sent = signal.SIGKILL
                except ProcessLookupError:
                    pass
                except PermissionError as signal_error:
                    incomplete = True
                    error = f"KILL refused for owned group {group}: {signal_error}"
                if not incomplete and not _wait_for_group_exit(group, GROUP_KILL_GRACE_SECONDS, process):
                    incomplete = True
                    error = f"owned group {group} still exists after KILL deadline"
        try:
            process.wait(timeout=GROUP_TERM_GRACE_SECONDS + GROUP_KILL_GRACE_SECONDS)
        except subprocess.TimeoutExpired:
            incomplete = True
            error = error or f"owned leader {process.pid} was not reaped before deadline"
    finally:
        for number, handler in previous.items():
            signal.signal(number, handler)
    return {
        "returnCode": process.returncode,
        "terminationSignal": sent,
        "leftoverDetected": leftover,
        "cleanupIncomplete": incomplete,
        "cleanupError": error,
    }


def _run_stage(
    name: str,
    argv: list[str],
    environment: dict[str, str],
    log_path: Path,
    timeout: float,
    stages: list[dict[str, Any]],
) -> None:
    started = time.monotonic()
    record: dict[str, Any] = {
        "name": name,
        "command": argv,
        "status": "running",
        "log": str(log_path),
        "timeoutSeconds": timeout,
    }
    stages.append(record)
    process: subprocess.Popen[Any] | None = None
    try:
        with log_path.open("xb") as log:
            process = subprocess.Popen(
                argv,
                stdin=subprocess.DEVNULL,
                stdout=log,
                stderr=subprocess.STDOUT,
                start_new_session=True,
                env=environment,
            )
            try:
                return_code = process.wait(timeout=timeout)
            except subprocess.TimeoutExpired as error:
                cleanup = _drain_owned_group(process, terminate_leader=True)
                record.update(
                    status="timed-out",
                    returnCode=cleanup["returnCode"],
                    terminationSignal=cleanup["terminationSignal"],
                    cleanupIncomplete=cleanup["cleanupIncomplete"],
                )
                if cleanup["cleanupError"]:
                    record["cleanupError"] = cleanup["cleanupError"]
                raise StageError(
                    f"{name} timed out after {timeout:g}s; "
                    f"cleanupIncomplete={cleanup['cleanupIncomplete']}"
                ) from error
            cleanup = _drain_owned_group(process, terminate_leader=False)
            record["returnCode"] = return_code
            record["leftoverDetected"] = cleanup["leftoverDetected"]
            record["cleanupIncomplete"] = cleanup["cleanupIncomplete"]
            if cleanup["terminationSignal"] is not None:
                record["terminationSignal"] = cleanup["terminationSignal"]
            if cleanup["cleanupError"]:
                record["cleanupError"] = cleanup["cleanupError"]
            if return_code < 0:
                record["terminationSignal"] = -return_code
            if cleanup["leftoverDetected"] or cleanup["cleanupIncomplete"]:
                record["status"] = "abnormal-leftover"
                raise StageError(
                    f"{name} left processes in its owned group; "
                    f"cleanupIncomplete={cleanup['cleanupIncomplete']}"
                )
            if return_code != 0:
                record["status"] = "failed"
                raise StageError(f"{name} exited {return_code}; see {log_path}")
            record["status"] = "succeeded"
    except (KeyboardInterrupt, Cancelled) as error:
        if process is not None:
            cleanup = _drain_owned_group(process, terminate_leader=True)
            record.update(
                status="cancelled",
                returnCode=cleanup["returnCode"],
                terminationSignal=cleanup["terminationSignal"],
                cleanupIncomplete=cleanup["cleanupIncomplete"],
            )
            if cleanup["cleanupError"]:
                record["cleanupError"] = cleanup["cleanupError"]
        else:
            record["status"] = "cancelled"
        suffix = "; cleanupIncomplete=true" if record.get("cleanupIncomplete") else ""
        raise Cancelled(f"cancelled during {name}{suffix}") from error
    except OSError as error:
        record["status"] = "failed-to-start"
        record["error"] = str(error)
        raise StageError(f"{name} could not start: {error}") from error
    finally:
        record["durationSeconds"] = round(time.monotonic() - started, 6)


def _checkpoint_directory(path: Path, label: str) -> None:
    _directory(path, label)


def _manifest_summary(path: Path) -> dict[str, Any]:
    _regular(path, "engine manifest")
    if path.stat().st_size > 4 * 1024 * 1024:
        raise BuildError(f"engine manifest exceeds 4 MiB: {path}")
    value = _read_json(path, "engine manifest")
    if not isinstance(value, dict) or not isinstance(value.get("files"), list):
        raise BuildError(f"engine manifest has invalid structure: {path}")
    return {
        "path": str(path),
        "sha256": _sha256(path),
        "schemaVersion": value.get("schemaVersion"),
        "kind": value.get("kind"),
        "fileCount": len(value["files"]),
    }


def _last_json_object(path: Path, label: str) -> dict[str, Any]:
    try:
        lines = path.read_text(encoding="utf-8").splitlines()
    except (OSError, UnicodeError) as error:
        raise BuildError(f"{label} log is unreadable: {path}: {error}") from error
    for line in reversed(lines):
        try:
            value = json.loads(line)
        except json.JSONDecodeError:
            continue
        if isinstance(value, dict):
            return value
    raise BuildError(f"{label} did not emit its JSON package report: {path}")


def _json_report(path: Path, label: str) -> dict[str, Any]:
    value = _read_json(path, label)
    if not isinstance(value, dict):
        raise BuildError(f"{label} root must be an object: {path}")
    return value


def _write_report_exclusive(path: Path, value: dict[str, Any]) -> None:
    payload = json.dumps(value, ensure_ascii=False, sort_keys=True, indent=2).encode("utf-8") + b"\n"
    try:
        descriptor = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
    except OSError as error:
        raise BuildError(f"report path is not new or writable: {path}: {error}") from error
    try:
        with os.fdopen(descriptor, "wb") as handle:
            handle.write(payload)
            handle.flush()
            os.fsync(handle.fileno())
    except (OSError, ValueError) as error:
        try:
            path.unlink()
        except OSError:
            pass
        raise BuildError(f"report write/flush/fsync failed: {path}: {error}") from error
    try:
        directory = os.open(path.parent, os.O_RDONLY)
        try:
            os.fsync(directory)
        finally:
            os.close(directory)
    except OSError as error:
        raise BuildError(f"report was published but directory synchronization failed: {path}: {error}") from error


def _base_report(preflight: dict[str, Any], config_path: Path, run_root: Path) -> dict[str, Any]:
    config = preflight["config"]
    summarized_config = {
        key: config[key]
        for key in REQUIRED_CONFIG
        if key != "signingIdentity"
    }
    summarized_config["signingIdentity"] = config["signingIdentity"]
    return {
        "schemaVersion": REPORT_VERSION,
        "task": "D-MB-BUILD-01",
        "specRevision": 3,
        "contract": "MB-BUILD2",
        "status": "running",
        "runtimeVerification": "not-run",
        "source": {
            "root": str(preflight["paths"]["sourceRoot"]),
            "head": preflight["sourceHead"],
            "uncommittedChanges": preflight["sourceChanges"],
            "snapshot": preflight["sourceSnapshot"],
        },
        "config": {
            "path": str(config_path),
            "sha256": preflight["configDigest"],
            "schemaVersion": SCHEMA_VERSION,
            "values": summarized_config,
        },
        "runRoot": str(run_root),
        "toolVersions": preflight["toolVersions"],
        "swiftPackageCheckouts": preflight["checkoutRevisions"],
        "networkControl": "Git prompts/config updates disabled and Xcode offline flags requested; not a claim of system network isolation",
        "stages": [],
        "packageReports": {},
        "engineManifests": {},
    }


def _execute(preflight: dict[str, Any], config_path: Path, run_root: Path, timeout: float) -> tuple[dict[str, Any], Path]:
    paths = preflight["paths"]
    config = preflight["config"]
    try:
        run_root.mkdir(mode=0o700)
        directories = {
            name: run_root / name
            for name in ("artifacts", "cache", "evidence", "logs", "output", "tmp")
        }
        for directory in directories.values():
            directory.mkdir(mode=0o700)
    except OSError as error:
        raise BuildError(f"could not create isolated run directories: {error}") from error

    report_path = directories["evidence"] / "build-development-report.json"
    report = _base_report(preflight, config_path, run_root)
    before = _protected_snapshot(paths, preflight["lockPath"])

    source_packages = directories["cache"] / "SourcePackages-App"
    try:
        shutil.copytree(paths["sourcePackagesTemplate"], source_packages, symlinks=True, copy_function=shutil.copy2)
    except (OSError, shutil.Error) as error:
        report.update(status="failed", error=f"copy isolated SwiftPM template: {error}")
        _write_report_exclusive(report_path, report)
        raise BuildError(report["error"]) from error
    try:
        _validate_copy_tree(paths["sourcePackagesTemplate"], "sourcePackagesTemplate after copy")
        source_revisions = _verify_checkouts(
            paths["sourcePackagesTemplate"],
            preflight["pins"],
            preflight["tools"]["git"],
            preflight["environment"],
            "sourcePackagesTemplate after copy",
        )
        if source_revisions != preflight["checkoutRevisions"]:
            raise BuildError("sourcePackagesTemplate checkout revisions changed during copy")
        _validate_copy_tree(source_packages, "isolated SourcePackages")
        _verify_checkouts(
            source_packages,
            preflight["pins"],
            preflight["tools"]["git"],
            preflight["environment"],
            "isolated SourcePackages",
        )
    except (BuildError, OSError, shutil.Error, UnicodeError) as caught:
        error = caught if isinstance(caught, BuildError) else BuildError(
            f"packaging orchestration I/O failure: {caught}"
        )
        report.update(status="failed", error=str(error))
        _write_report_exclusive(report_path, report)
        raise error

    derived_data = directories["cache"] / "DerivedData"
    cache_paths = {
        "clang": directories["cache"] / "ClangModuleCache",
        "swift": directories["cache"] / "SwiftModuleCache",
        "python": directories["cache"] / "PythonCache",
    }
    for path in (derived_data, *cache_paths.values()):
        path.mkdir()
    environment = preflight["environment"].copy()
    environment.update({
        "DEVELOPER_DIR": str(paths["developerDirectory"]),
        "D_DEVELOPMENT_ROOT": str(run_root),
        "D_SIGNING_CONFIG": str(paths["signingConfig"]),
        "PYTHONDONTWRITEBYTECODE": "1",
        "PYTHONPYCACHEPREFIX": str(cache_paths["python"]),
        "TMPDIR": str(directories["tmp"]) + "/",
        "CLANG_MODULE_CACHE_PATH": str(cache_paths["clang"]),
        "SWIFT_MODULE_CACHE_PATH": str(cache_paths["swift"]),
        "MODULE_CACHE_DIR": str(cache_paths["clang"]),
        SUPERVISOR_ENVIRONMENT_KEY: str(os.getpid()),
        "PATH": ":".join((
            str(paths["developerDirectory"] / "usr/bin"),
            str(Path(sys.executable).parent),
            "/usr/bin", "/bin",
        )),
    })

    stages: list[dict[str, Any]] = report["stages"]
    built_app = derived_data / "Build/Products/Debug" / (DEFAULT_PRODUCT_NAME + ".app")
    audio_app = directories["artifacts"] / "D Audio.app"
    video_engine = directories["artifacts"] / "VideoEngine.dengine"
    final_app = directories["output"] / "D Development.app"
    video_package_report = directories["evidence"] / "package-video-report.json"
    stage_plan = (
        (
            "build-local",
            [
                "/bin/bash", str(preflight["scripts"]["build-local"]),
                "--derived-data-path", str(derived_data),
                "--source-packages-path", str(source_packages),
                "--log-path", str(directories["logs"] / "build-local-xcode.log"),
                "--offline",
            ],
            directories["logs"] / "01-build-local.log",
        ),
        (
            "package-audio-app",
            [
                str(preflight["tools"]["python"]), "-B", str(preflight["scripts"]["package-audio"]),
                "--app", str(built_app),
                "--python-root", str(paths["pythonRoot"]),
                "--sa3-site-packages", str(paths["sa3SitePackages"]),
                "--mrt2-site-packages", str(paths["mrt2SitePackages"]),
                "--identity", config["signingIdentity"],
                "--output", str(audio_app),
            ],
            directories["logs"] / "02-package-audio.log",
        ),
        (
            "prepare-video-engine",
            [
                str(preflight["tools"]["python"]), "-B", str(preflight["scripts"]["prepare-video"]),
                "--python-root", str(paths["pythonRoot"]),
                "--site-packages", str(paths["videoSitePackages"]),
                "--video-root", str(paths["sourceRoot"] / "Engines/mlx.video.wan21"),
                "--audio-provider-directory", str(paths["sourceRoot"] / "Backends/Audio/Python"),
                "--tokenizer", str(paths["tokenizerDirectory"]),
                "--output", str(video_engine),
            ],
            directories["logs"] / "03-prepare-video.log",
        ),
        (
            "package-video-app",
            [
                str(preflight["tools"]["python"]), "-B", str(preflight["scripts"]["package-video"]),
                "--app", str(audio_app),
                "--engine", str(video_engine),
                "--identity", config["signingIdentity"],
                "--output", str(final_app),
                "--report", str(video_package_report),
            ],
            directories["logs"] / "04-package-video.log",
        ),
    )

    try:
        for index, (name, argv, log_path) in enumerate(stage_plan):
            _run_stage(name, argv, environment, log_path, timeout, stages)
            if index == 0:
                _checkpoint_directory(built_app, "build-local output App")
            elif index == 1:
                _checkpoint_directory(audio_app, "audio package output App")
                report["packageReports"]["audio"] = _last_json_object(log_path, "audio package")
                for engine in ENGINE_NAMES[:2]:
                    report["engineManifests"][engine] = _manifest_summary(
                        audio_app / "Contents/Resources" / engine / "engine.json"
                    )
            elif index == 2:
                _checkpoint_directory(video_engine, "prepared video engine")
                report["engineManifests"][ENGINE_NAMES[2]] = _manifest_summary(video_engine / "engine.json")
            else:
                _checkpoint_directory(final_app, "final packaged App")
                report["packageReports"]["video"] = _json_report(video_package_report, "video package report")
                final_manifests: dict[str, Any] = {}
                for engine in ENGINE_NAMES:
                    final_manifests[engine] = _manifest_summary(
                        final_app / "Contents/Resources" / engine / "engine.json"
                    )
                report["engineManifests"] = final_manifests

        after = _protected_snapshot(paths, preflight["lockPath"])
        if after != before:
            raise BuildError("a protected config, lock, or input root changed during packaging")
        final_head = _command_output(
            [str(preflight["tools"]["git"]), "-C", str(paths["sourceRoot"]), "rev-parse", "HEAD"],
            preflight["environment"],
            "re-read source HEAD",
        ).lower()
        final_snapshot, final_changes = _source_snapshot(
            paths["sourceRoot"], preflight["tools"]["git"], preflight["environment"],
        )
        report["source"]["finalSnapshot"] = final_snapshot
        if (
            final_head != preflight["sourceHead"]
            or final_changes != preflight["sourceChanges"]
            or final_snapshot != preflight["sourceSnapshot"]
        ):
            raise BuildError("source HEAD, status, index, or dirty content changed during packaging")
        if report["packageReports"]["video"].get("status") != "packaged":
            raise BuildError("video package report does not declare status=packaged")
        if report["packageReports"]["video"].get("runtimeVerification") != "not-run":
            raise BuildError("video package report has unexpected runtimeVerification")
        report.update(
            status="packaged",
            runtimeVerification="not-run",
            finalApp=str(final_app),
            protectedInputsUnchanged=True,
        )
        _write_report_exclusive(report_path, report)
        return report, report_path
    except Cancelled as error:
        report.update(status="cancelled", error=str(error))
        try:
            _write_report_exclusive(report_path, report)
        except BuildError as report_error:
            raise Cancelled(f"{error}; report failure: {report_error}") from report_error
        raise
    except (BuildError, OSError, shutil.Error, UnicodeError) as caught:
        error = caught if isinstance(caught, BuildError) else BuildError(
            f"packaging orchestration I/O failure: {caught}"
        )
        report.update(status="failed", error=str(error))
        retained = final_app if final_app.is_dir() and not final_app.is_symlink() else None
        if retained is not None:
            report["retainedPublishedApp"] = str(retained)
        try:
            _write_report_exclusive(report_path, report)
        except BuildError as report_error:
            suffix = f"; packaged App retained at {retained}" if retained is not None else ""
            raise BuildError(f"{error}; report failure: {report_error}{suffix}") from report_error
        raise error


IDENTITY_CONFIG = "Release/Identity.xcconfig"
CONTACT_SETTINGS = {"D_SUPPORT_EMAIL": "DSupportEmail", "D_SUPPORT_URL": "DSupportURL",
                    "D_PRIVACY_URL": "DPrivacyURL"}
IDENTITY_KEYS = {"D_PRODUCT_FILE_NAME", "D_DISPLAY_NAME", "D_RELEASE_BUNDLE_ID", "D_RELEASE_TEAM",
                 "D_COPYRIGHT", "D_USES_NON_EXEMPT_ENCRYPTION", "D_DPROJECT_TYPE",
                 "D_DPROJECT_EXTENSION", "D_PROJECT_ICON_FILE", *CONTACT_SETTINGS}
PREVIEW_MARKERS = ("DDeliveryChannel", "DSourceCommit", "DDeliveryCommit", "DProductInputSHA256",
                   "DResourceManifestSHA256", "DBuildConfiguration")


def _prepared_product_path(path: str) -> bool:
    """Docs and personal Xcode schemes cannot alter this explicit scheme build."""
    return not (path.startswith("docs/") or ("/" not in path and path.endswith(".md"))
                or "/xcuserdata/" in path)


def _prepared_source(root: Path, production: str, delivery: str) -> dict[str, str]:
    def git(*args: str) -> bytes:
        return subprocess.check_output(["git", "-C", str(root), *args])
    if Path(git("rev-parse", "--show-toplevel").decode().strip()).resolve() != root.resolve():
        raise BuildError("build source must be the actual Git root")
    for label, value in [("production", production), ("delivery", delivery)]:
        if re.fullmatch(r"[0-9a-f]{40}", value) is None or git("rev-parse", value + "^{commit}").decode().strip() != value:
            raise BuildError(label + " must identify a full commit")
    if git("rev-parse", "HEAD").decode().strip() != delivery:
        raise BuildError("delivery must be the actual build checkout HEAD")
    ancestor = subprocess.run(["git", "-C", str(root), "merge-base", "--is-ancestor", production, delivery])
    if ancestor.returncode != 0:
        raise BuildError("production is not a verified ancestor (status " + str(ancestor.returncode) + ")")
    differences = git("diff", "--name-only", "-z", production, "--")
    untracked = git("ls-files", "--others", "--exclude-standard", "-z")
    staged = git("diff", "--cached", "--name-only", "-z", production, "--")
    blocked = sorted({os.fsdecode(p) for p in (differences + untracked + staged).split(b"\0")
                      if p and _prepared_product_path(os.fsdecode(p))})
    if blocked:
        raise BuildError("product input differs from production: " + ", ".join(blocked[:20]))
    # Track all actual product bytes too, so an edit during compilation cannot be
    # labelled with a clean commit, even if it is subsequently staged differently.
    paths = [p for p in git("ls-files", "-z").split(b"\0")
             if p and _prepared_product_path(os.fsdecode(p))]
    if os.path.lexists(root / IDENTITY_CONFIG) and os.fsencode(IDENTITY_CONFIG) not in paths:
        raise BuildError("release identity must be part of the product commit")
    contents = _content_snapshot(root, paths, "product")
    return {"production": production, "delivery": delivery, "productSHA256": contents["sha256"]}


def _identity_settings(root: Path, channel: str) -> dict[str, str]:
    """Read only literal identity settings. Never evaluate xcconfig expressions as paths or commands."""
    path = root / IDENTITY_CONFIG
    if channel == "preview" and not os.path.lexists(path):
        return {}
    _reject_symlink_ancestors(path, "release identity")
    _regular(path, "release identity")
    settings = {}
    for line in path.read_text(encoding="utf-8-sig").splitlines():
        line = line.strip()
        if not line or line.startswith("//"):
            continue
        key, separator, raw = line.partition("=")
        key = key.strip()
        if key not in IDENTITY_KEYS:
            if key.split("[")[0].strip() in IDENTITY_KEYS:
                raise BuildError("conditional release identity is unsupported: " + key)
            continue
        if not separator or key in settings:
            raise BuildError("invalid or duplicate release identity: " + key)
        value = re.split(r"\s+//", raw, maxsplit=1)[0].strip()
        if value.startswith('"') and value.endswith('"') and len(value) >= 2:
            value = value[1:-1]
        if key in {"D_SUPPORT_URL", "D_PRIVACY_URL"}:
            value = value.replace("$()", "")
        if not value.isprintable() or any(c in value for c in ('"', '\\', '$')):
            raise BuildError("expected a literal release identity: " + key)
        settings[key] = value
    return settings


def _product_name(name: str) -> str:
    # Used as a single component in staging, signature checks and retirement.
    if (not isinstance(name, str) or not re.fullmatch(r"[\w][\w .()+-]*", name)
            or name.endswith((" ", ".")) or name.lower().endswith(".app")):
        raise BuildError("invalid productName")
    return name


def _prepared_settings(root: Path, cfg: dict[str, str]) -> dict[str, str]:
    channel = cfg.get("channel", "preview")
    if channel not in {"preview", "store"}:
        raise BuildError("channel must be preview or store")
    settings = _identity_settings(root, channel)
    product = _product_name(cfg.get("productName", settings.get("D_PRODUCT_FILE_NAME") or DEFAULT_PRODUCT_NAME))
    display = cfg.get("displayName", settings.get("D_DISPLAY_NAME") or DEFAULT_PRODUCT_NAME)
    if (not display.isprintable() or not display.strip() or display != display.strip()
            or any(c in display for c in ('"', '\\', '$', '//', '/*'))):
        raise BuildError("invalid displayName")
    if channel == "store":
        if cfg["configuration"] != "Release":
            raise BuildError("store requires Release")
        if (cfg["bundleID"].lower() == "first-test.d"
                or not re.fullmatch(r"[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+", cfg["bundleID"])):
            raise BuildError("store requires an independent bundle ID")
        for key, field in (("D_RELEASE_BUNDLE_ID", "bundleID"), ("D_RELEASE_TEAM", "signingTeam")):
            if settings.get(key) and settings[key] != cfg[field]:
                raise BuildError("store identity mismatch: " + key)
    return {**settings, "D_PRODUCT_FILE_NAME": product, "D_DISPLAY_NAME": display}


def _expand_identity(value: Any, settings: dict[str, str]) -> Any:
    # Expand the complete literals used by the Info template, including its
    # nested document types. Compare against exactly what Xcode should sign.
    if isinstance(value, list):
        return [_expand_identity(item, settings) for item in value]
    if isinstance(value, dict):
        return {k: _expand_identity(v, settings) for k, v in value.items()
                if not (k in {"CFBundleTypeIconFile", "UTTypeIconFile"}
                        and v == "$(D_PROJECT_ICON_FILE)" and not settings.get("D_PROJECT_ICON_FILE"))}
    if isinstance(value, str) and value.startswith("$(D_"):
        key = value[2:-1]
        if not value.endswith(")") or key not in IDENTITY_KEYS or key not in settings:
            raise BuildError("unsupported or missing identity field: " + value)
        if not settings[key] and key not in CONTACT_SETTINGS:
            raise BuildError("missing identity value: " + key)
        return settings[key]
    return value


def _prepared_info(source: Path, production: str, delivery: str, *, channel: str = "preview",
                   settings: dict[str, str] | None = None) -> dict[str, Any]:
    settings = settings or {}
    value = _expand_identity(plistlib.loads(source.read_bytes()), settings)
    for key, expected in [("DSourceCommit", production), ("DDeliveryCommit", delivery)]:
        if key in value and value[key] != expected:
            raise BuildError("stale source Info marker: " + key)
        value[key] = expected
    from datetime import datetime, timedelta, timezone
    epoch = subprocess.check_output(
        ["git", "-C", str(source.parent), "show", "-s", "--format=%ct", production], text=True)
    stamp = datetime.fromtimestamp(int(epoch), timezone(timedelta(hours=9)))
    value["DBuildLabel"] = stamp.strftime("%Y.%m.%d-%H%M")
    value["CFBundleShortVersionString"] = "1.0"
    value["CFBundleDisplayName"] = settings.get("D_DISPLAY_NAME") or DEFAULT_PRODUCT_NAME
    for key, field in CONTACT_SETTINGS.items():
        if settings.get(key):
            value[field] = settings[key]
        else:
            value.pop(field, None)
    if channel == "store":
        for key in PREVIEW_MARKERS:
            value.pop(key, None)
        value["CFBundleVersion"] = stamp.strftime("%Y.%m%d.%H%M")
        if settings.get("D_COPYRIGHT"):
            value["NSHumanReadableCopyright"] = settings["D_COPYRIGHT"]
        encryption = settings.get("D_USES_NON_EXEMPT_ENCRYPTION", "")
        if encryption not in {"", "YES", "NO"}:
            raise BuildError("D_USES_NON_EXEMPT_ENCRYPTION must be blank, YES or NO")
        if encryption:
            value["ITSAppUsesNonExemptEncryption"] = encryption == "YES"
        else:
            value.pop("ITSAppUsesNonExemptEncryption", None)
    else:
        value["CFBundleVersion"] = value["DBuildLabel"]
        value["DDeliveryChannel"] = "local-preview"
    for declaration in value.get("CFBundleDocumentTypes", []):
        declaration["LSHandlerRank"] = "Owner" if channel == "store" else "None"
    return value


def _reject_test_artifacts(app: Path) -> None:
    """A reused build directory must not publish XCTest products as an ordinary App."""
    def unreadable(error: OSError) -> None:
        raise BuildError("cannot inspect ordinary candidate: " + str(error)) from error
    for root, directories, files in os.walk(app, followlinks=False, onerror=unreadable):
        for name in directories + files:
            if name.lower().endswith((".xctest", ".xctest.dsym")):
                relative = (Path(root) / name).relative_to(app)
                raise BuildError("test artifact in ordinary candidate: " + str(relative))


def _copy_prepared_app(core: Any, source: Path, destination: Path, run_root: Path,
                       timeout: float, stages: list[dict[str, Any]], *,
                       prefix: str = "copy-signed-app-") -> dict[str, Any]:
    deadline = time.monotonic() + timeout
    def run(kind: str, command: list[str]) -> bool:
        remaining = deadline - time.monotonic()
        if remaining <= 0: raise StageError("candidate publication exhausted its stage deadline")
        name = prefix + kind
        try:
            _run_stage(name, command, dict(os.environ), run_root / (name + ".log"), remaining, stages)
            return True
        except StageError:
            # Only an ordinary completed clone failure may try full copy. A
            # timeout/cancel/undrained group must abort instead of duplicating it.
            record = stages[-1]
            if kind == "clone" and record.get("status") == "failed" and not record.get("cleanupIncomplete"):
                return False
            raise
    return core.copy_tree_bounded(source, destination, runner=run)


# D-RC-01. Only on the private Release staging copy, before signing.
# Never prune a dependency update by filename alone. The reviewed set for
# each engine is pinned by sorted path and content digest. Unknown versions
# retain everything and remain subject to check_store's independent scan.
_TEST_PATH = re.compile(
    r"(?:python/lib/python3[.]12/site-packages|vendor/acestep)/"
    r"(?:.*/)?(?:tests?/.*|test_[^/]*|[^/]+_test|test)[.](?:pyc?|swift|m|mm|c|cpp|sh)$"
)
# Never prune these imports by name. Only reviewed, whole-inventory matches
# with patched consumers can drop the corresponding modules.
_RUNTIME_IMPORTS = (
    "/torch/_inductor/test_operators.py",
    "/accelerate/commands/test.py",
    "/accelerate/test_utils/scripts/test_script.py",
    "/accelerate/test_utils/scripts/test_ops.py",
    "/accelerate/test_utils/scripts/test_sync.py",
)


_SITE = "python/lib/python3.12/site-packages"
_REVIEWED_DROPS = {
    "ACEMusicEngine.dengine": {_SITE + path for path in _RUNTIME_IMPORTS},
    "VideoEngine.dengine": {_SITE + _RUNTIME_IMPORTS[0]},
    "SingingEngine.dengine": {_SITE + _RUNTIME_IMPORTS[0]},
}
_TORCH_EDITS = {
    "torch/_dynamo/trace_rules.py": [
        (b"import torch._inductor.test_operators\n", b""),
        (b'    "torch._inductor.test_operators",\n', b"")],
    "torch/_inductor/lowering.py": [
        (b"from . import config, inductor_prims, ir, test_operators  # NOQA: F401\n",
         b"from . import config, inductor_prims, ir  # NOQA: F401\n"),
        (b"@register_lowering(torch.ops._inductor_test.realize)\ndef _realize(x):\n    x.realize()\n    return clone(x)\n\n\n", b"")],
}
_ACE_EDITS = {
    **_TORCH_EDITS,
    "accelerate/commands/accelerate_cli.py": [
        (b"from accelerate.commands.test import test_command_parser\n", b""),
        (b"    test_command_parser(subparsers=subparsers)\n", b"")],
    "accelerate/test_utils/__init__.py": [
        (b"from .scripts import test_script, test_sync, test_ops  # isort: skip\n", b"")],
}


def _edit_test_imports(root, name, rows, drop):
    """Patch only the reviewed Release copy, before regenerating both inventories."""
    if not _REVIEWED_DROPS[name] <= (drop & rows.keys()):
        raise BuildError("Release test exclusions mismatch")
    edits = _ACE_EDITS if name == "ACEMusicEngine.dengine" else _TORCH_EDITS
    for key, changes in edits.items():
        rel = _SITE + "/" + key
        path = root / rel
        if (rel in drop or rel not in rows or path.resolve() != path or
                not path.is_file() or path.stat().st_nlink != 1):
            raise BuildError("Unsafe release patch path: " + rel)
        row = rows[rel]
        data = path.read_bytes()
        if hashlib.sha256(data).hexdigest() != row["sha256"]:
            raise BuildError("Release patch digest mismatch: " + rel)
        for old, new in changes:
            if data.count(old) != 1:
                raise BuildError("Release patch drift: " + rel)
            data = data.replace(old, new, 1)
        ast.parse(data, filename=rel)
        with tempfile.NamedTemporaryFile(dir=root.parent.parent, delete=False) as fp:
            fp.write(data)
            os.fchmod(fp.fileno(), stat.S_IMODE(path.stat().st_mode))
        os.replace(fp.name, path)
        row.update(sizeBytes=len(data), sha256=hashlib.sha256(data).hexdigest())


def _validate_shared_providers(root: Path, manifest: dict, contracts: dict) -> None:
    """Check each consumer, including shared modules outside the per-engine source folders."""
    shared = root / "Backends/Audio/Python"
    common, seen = set(), set()
    for spec in contracts.values():
        common.update(seen.intersection(spec["required"]))
        seen.update(spec["required"])
    for name, engine in manifest["engines"].items():
        files = {row["path"]: row["sha256"] for row in engine["files"]}
        for rel in contracts[name]["required"]:
            path = Path(rel)
            if path.parent != Path("provider") or path.suffix != ".py":
                continue
            source = shared / path.name
            if not source.exists() and rel not in common:
                continue  # An engine-specific provider, checked separately.
            _regular(source, "shared provider source")
            if any((root / "Engines").glob("*/Python/" + path.name)):
                raise BuildError(f"ambiguous shared provider source for {rel}")
            if files.get(rel) != _sha256(source):
                raise BuildError(f"prepared shared provider missing or stale in {name}: {rel}")


def _check_signed_providers(core, root, manifest, providers, *, required):
    selected = set()
    for name, (key, recipe, model_id) in providers.items():
        if (name in manifest["engines"]) != required:
            raise BuildError("signed process does not match channel: " + name)
        if not required:
            continue
        records = manifest["engines"][name]["files"]
        actual = {r["path"]: r["sha256"] for r in records
                  if r["path"].startswith("provider/") or r["path"] == "model.json"}
        try:
            sources = core._process_sources(root, key, recipe, model_id)
        except core.ResourceError as exc:
            raise BuildError(str(exc)) from exc
        expected = {}
        for rel, src in sources.items():
            _reject_symlink_ancestors(src.parent, rel)
            _regular(src, rel)
            expected[rel] = _sha256(src)
        if actual != expected:
            raise BuildError("unexpected, missing or stale signed provider: " + name)
        selected.add(key)
    return selected


def _validate_providers(root: Path, manifest: dict, *, release: bool = False, selected=frozenset()) -> None:
    """An older resource set can still be internally consistent but speak a different protocol."""
    packages = [{row["path"]: row["sha256"] for row in engine["files"] if row["path"].startswith("provider/")}
                for engine in manifest["engines"].values()]
    excluded = set()
    required = set()
    for descriptor in (root / "Engines").glob("*/engine.json"):
        engine = json.loads(descriptor.read_bytes())
        if engine["mode"] != "subprocess":
            continue
        provider = descriptor.parent / "Python"
        private = engine.get("developmentOnly") is True
        scripts = sorted(provider.rglob("*.py") if private else provider.glob("*.py"))
        if not scripts:
            raise BuildError(f"missing provider source for {descriptor.parent.name}")
        expected = {}
        for script in scripts:
            _regular(script, "provider source")
            expected["provider/" + script.relative_to(provider).as_posix()] = _sha256(script)
        if private and descriptor.parent.name not in selected and (release or engine.get("signedTrialProcess")):
            excluded.update(expected)
            continue
        required.update(expected)
        if sum(expected.items() <= package.items() for package in packages) != 1:
            raise BuildError(f"prepared provider missing, ambiguous or stale for {descriptor.parent.name}")
    for package in packages:
        unexpected = (excluded - required).intersection(package)
        if unexpected:
            raise BuildError(f"development-only provider staged for release: {sorted(unexpected)}")


def _test_resources(inventory):
    return sorted((row["path"], row["sha256"]) for row in inventory["files"]
                  if _TEST_PATH.fullmatch(row["path"]) and not row["path"].endswith(_RUNTIME_IMPORTS))


def _test_digest(inventory):
    # A new importer can depend on an unchanged test module. Pin consumers
    # and manifest too, before thinning changes any native files.
    items = sorted((row['path'], row['sha256']) for row in inventory['files'])
    return hashlib.sha256(json.dumps(items, separators=(",", ":")).encode()).hexdigest()


_REVIEWED_TESTS = {
    "SingingEngine.dengine": "f0965cd0a727e123a99b831158e776dcc0c3794dc355f6edfe9ced773dd93528",
    "ACEMusicEngine.dengine": "fb0d05d6007f480478030ab3e3397af89ed147afe7cd48ade70d05eaa20ec161",
    "AudioEngine.dengine": "beb55940aa395f05f8bd36d20ee9e59bcb8a0dce4454283bff9ce5bd96ec2a63",
    "ExternalVideoEngine.dengine": "b07249ff1d36d9f9a675443bec3ae14dbfca94e2f282f6072605186b8ff4270a",
    "MRT2MusicEngine.dengine": "2679bd68239d52ed6dfddcf41af3038198bac6a6becc9b821775a1e549f5110b",
    "PitchEngine.dengine": "37f83b137b7d622b70e47c8dfb62d7953079c1ea1ce14d0ca980b5dfd94c6387",
    "VideoEngine.dengine": "f26d510d81224fb32960abe523faa29302dcbc3267dcdbe28a59584b04cb3637"
}


# D-ARCH-01 U7. Only omit inventoried installer, GUI and remote-transfer
# dependencies from offline Release copies. Any new path, changed hash or
# unreviewed environment keeps the complete runtime until independently checked.
_OFFLINE_ONLY = re.compile(r"^(?:python/(?:bin/pip(?:3(?:\.\d+)?)?|lib/(?:libtcl[^/]*\.dylib|libtk[^/]*\.dylib|python3\.\d+/(?:ensurepip/.+|tkinter/.+|lib-dynload/_tkinter\..+\.so|site-packages/(?:pip(?:-[^/]+\.dist-info)?/.+|hf_xet(?:-[^/]+\.dist-info)?/.+|PIL/(?:_imagingtk\..+|_tkinter_finder\.py|ImageTk\.py))))))$")
# [entire consumer and dependency tree, exact omission list]
_REVIEWED_OFFLINE = {
    "ACEMusicEngine.dengine": [
        "fb0d05d6007f480478030ab3e3397af89ed147afe7cd48ade70d05eaa20ec161",
        "2758813d23c48fa5ca812a49abddbcb39f4f1f5e0b7cc0ca8ad0f2c885267cad"
    ],
    "AudioEngine.dengine": [
        "beb55940aa395f05f8bd36d20ee9e59bcb8a0dce4454283bff9ce5bd96ec2a63",
        "f59edbed5fa5962cd0400d219bbb808beebbe64bddccdcdee6a0b8625b2f4a97"
    ],
    "ExternalVideoEngine.dengine": [
        "b07249ff1d36d9f9a675443bec3ae14dbfca94e2f282f6072605186b8ff4270a",
        "c7d88f6fef2c491719ef30809aa481227c5bd7f90795476957e80f27ec90a067"
    ],
    "MRT2MusicEngine.dengine": [
        "2679bd68239d52ed6dfddcf41af3038198bac6a6becc9b821775a1e549f5110b",
        "17e1f7f7523ca39651ca4c28bb2a984ef0f6879fca9ed820f1da4ac43e029097"
    ],
    "PitchEngine.dengine": [
        "37f83b137b7d622b70e47c8dfb62d7953079c1ea1ce14d0ca980b5dfd94c6387",
        "8c9bf19ec43ee86fbcfd477b344be8868e0a2ffb0fdf82bc8c9fc6b217d483c5"
    ],
    "SingingEngine.dengine": [
        "f0965cd0a727e123a99b831158e776dcc0c3794dc355f6edfe9ced773dd93528",
        "8ad0689f9eaefdf589bee0bbc125cceda73b53584ca65b7471e50bcfa52d3f6b"
    ],
    "VideoEngine.dengine": [
        "f26d510d81224fb32960abe523faa29302dcbc3267dcdbe28a59584b04cb3637",
        "062cc271ff16da0849e5c77827544f684fe98a2be53f99d4ffdfde56236b2bad"
    ]
}


def _offline_inventory(inventory):
    return sorted((f["path"], f["sha256"]) for f in inventory["files"]
                  if _OFFLINE_ONLY.fullmatch(f["path"]))


def _offline_exclusions(manifest):
    result = {}
    for name, inventory in manifest["engines"].items():
        if name not in _REVIEWED_OFFLINE or inventory.get("symlinks"):
            continue
        full, omitted = _REVIEWED_OFFLINE[name]
        if _test_digest(inventory) != full:
            continue
        pairs = _offline_inventory(inventory)
        if pairs and hashlib.sha256(json.dumps(pairs, separators=(",", ":")).encode()).hexdigest() == omitted:
            result[name] = {path for path, _ in pairs}
    return result


def _without_excluded_slices(universal, offline):
    return {rel for rel in universal if Path(*rel.parts[2:]).as_posix() not in offline.get(rel.parts[1], set())}


def _prune_offline_folders(root, inventory, omitted):
    affected = {d.as_posix() for f in omitted for d in Path(f).parents if d != Path(".")}
    removed = set()
    for rel in sorted(affected, key=lambda x: -len(Path(x).parts)):
        path = root / rel
        if rel not in inventory["directories"] or not path.is_relative_to(root) or path != path.resolve():
            raise BuildError("Unreviewed runtime directory")
        if not any(path.iterdir()):
            path.rmdir()
            removed.add(rel)
    inventory["directories"] = [rel for rel in inventory["directories"] if rel not in removed]


def _release_exclusions(manifest):
    excluded = {}
    for name, review in _REVIEWED_TESTS.items():
        if name in manifest["engines"]:
            items = _test_resources(manifest["engines"][name])
            drop = {path for path, _ in items} | _REVIEWED_DROPS.get(name, set())
            if drop and _test_digest(manifest["engines"][name]) == review:
                # Statistical tests are part of scipy.stats, imported from its __init__.
                if name == "SingingEngine.dengine":
                    drop.difference_update({_SITE + "/scipy/stats/_bws_test.py", _SITE + "/scipy/stats/_page_trend_test.py"})
                excluded[name] = drop
    return excluded


def _trim_source_inventories(core, root: Path, rows: dict, drop: set[str]) -> None:
    """Keep nested runtime source pins in sync with the reviewed Release subset.

    Never infer the allowed set from whatever survived staging. The input must
    describe the *entire* verified vendor tree before any removal.
    """
    if not any(p.startswith("vendor/") for p in drop):
        return
    vendor = {p for p in rows if p.startswith("vendor/")}
    for rel, row in rows.items():
        if not rel.startswith("model-manifests/") or not rel.endswith(".json"):
            continue
        path = root / rel
        if path.resolve() != path or not path.is_relative_to(root) or _sha256(path) != row["sha256"]:
            raise BuildError("Release model manifest drift: " + rel)
        data = core._read_json(path, rel, 16 * 1024 * 1024)
        if not isinstance(data, dict) or "sourceFiles" not in data:
            continue
        sources = data["sourceFiles"]
        if not isinstance(sources, list):
            raise BuildError("Invalid source inventory: " + rel)
        seen, retained = set(), []
        for source in sources:
            if not isinstance(source, dict) or not isinstance(source.get("path"), str):
                raise BuildError("Invalid source row: " + rel)
            key = "vendor/" + source["path"]
            if (key not in vendor or key in seen or source.get("size") != rows[key]["sizeBytes"]
                    or source.get("sha256") != rows[key]["sha256"]):
                raise BuildError("Release source pin mismatch: " + key)
            seen.add(key)
            if key not in drop:
                retained.append(source)
        runtime_paths = {item["path"] for item in retained}
        patches = data.get("sourcePatches", [])
        if (seen != vendor or not retained or not isinstance(patches, list)
                or any(not isinstance(p, dict) or p.get("path") not in runtime_paths for p in patches)):
            raise BuildError("Incomplete Release source or patch inventory: " + rel)
        data["sourceFiles"] = retained
        updated = root.parent.parent / "runtime-source-inventory.json"
        core._write_json_new(updated, data)
        updated.chmod(stat.S_IMODE(path.stat().st_mode))
        os.replace(updated, path)
        row.update(sizeBytes=path.stat().st_size, sha256=_sha256(path))


def _thin_release_engines(core, stage: Path, original: dict, universal: list[Path]) -> dict:
    """Work only on a private copy. Keep the original arm64 signature and verify it."""
    expected = copy.deepcopy(original)
    exclusions = _release_exclusions(original)
    offline = _offline_exclusions(original)
    universal = _without_excluded_slices(universal, offline)
    changed = {name: set() for name in exclusions.keys() | offline.keys()}
    for relative in universal:
        directory, name, *parts = relative.parts
        if directory != core.ENGINE_DIRECTORY or name not in expected["engines"] or not parts:
            raise BuildError(f"unexpected universal resource: {relative}")
        changed.setdefault(name, set()).add(Path(*parts).as_posix())
    for name, paths in changed.items():
        root = stage / core.ENGINE_DIRECTORY / name
        inventory = expected["engines"][name]
        if core.inspect_engine(root, name) != inventory:
            raise BuildError("Release copy differs from original: " + name)
        rows = {item["path"]: item for item in inventory["files"]}
        manifest = core._read_json(root / "engine.json", name, 16 * 1024 * 1024)
        for relative in sorted(paths):
            path = root / relative
            thin = stage / "thin"
            subprocess.run(["/usr/bin/lipo", str(path), "-thin", "arm64", "-output", str(thin)],
                           check=True, timeout=30)
            thin.chmod(stat.S_IMODE(path.stat().st_mode))
            subprocess.run(["/usr/bin/codesign", "--verify", "--strict", str(thin)], check=True, timeout=30)
            os.replace(thin, path)
            rows[relative].update(sizeBytes=path.stat().st_size, sha256=_sha256(path))
        drop = exclusions.get(name, set())
        _trim_source_inventories(core, root, rows, drop)
        if drop and name in _REVIEWED_DROPS:
            _edit_test_imports(root, name, rows, drop)
        omitted = offline.get(name, set())
        drop = drop | omitted
        for relative in sorted(drop):
            path = root / relative
            if (not path.is_file() or path.resolve() != path or not path.is_relative_to(root)
                    or _sha256(path) != rows[relative]["sha256"] or relative in paths):
                raise BuildError("Release exclusion no longer matches the reviewed file")
            path.unlink()
        if omitted:
            _prune_offline_folders(root, inventory, omitted)
        inventory["files"] = [row for row in inventory["files"] if row["path"] not in drop]
        manifest["files"] = [row for row in inventory["files"] if row["path"] != "engine.json"]
        updated = stage / "engine.json"
        core._write_json_new(updated, manifest)
        updated.chmod(stat.S_IMODE((root / "engine.json").stat().st_mode))
        rows["engine.json"].update(sizeBytes=updated.stat().st_size, sha256=_sha256(updated))
        os.replace(updated, root / "engine.json")
    core._write_json_new(stage / core.RESOURCE_MANIFEST, expected)
    if core.validate_prepared(stage, inspect_macho=core.ReleaseArchitectures()) != expected:
        raise BuildError("Release resource inventory differs after thinning")
    return expected


def _check_candidate_payload(core, app: Path, release: bool, product: str = DEFAULT_PRODUCT_NAME) -> set[Path]:
    scan = core.ReleaseArchitectures() if release else None
    core.check_media_payload(app, inspect_macho=scan)
    if scan is None:
        return set()
    if (Path("Contents/MacOS") / _product_name(product)) not in scan.arm64:
        raise BuildError("Release main executable is missing or not arm64 Mach-O")
    return scan.arm64


def _candidate_executable(app: Path, product: str) -> Path:
    executable = app / "Contents/MacOS" / _product_name(product)
    _reject_symlink_ancestors(executable, "candidate executable")
    _regular(executable, "candidate executable")
    return executable


def _verify_built_info(actual: dict[str, Any], expected: dict[str, Any], cfg: dict[str, str]) -> None:
    fields = ["DBuildLabel", "CFBundleVersion", "CFBundleShortVersionString", "CFBundleDisplayName",
              "CFBundleDocumentTypes", *PREVIEW_MARKERS, *CONTACT_SETTINGS.values()]
    if cfg["configuration"] == "Release":
        fields.extend(["LSApplicationCategoryType", "NSHumanReadableCopyright"])
        if not expected.get("LSApplicationCategoryType") or not expected.get("NSHumanReadableCopyright"):
            raise BuildError("missing Release metadata")
    if cfg["channel"] == "store":
        fields.append("ITSAppUsesNonExemptEncryption")
        if any(key in actual for key in PREVIEW_MARKERS):
            raise BuildError("store App contains preview metadata")
    for item in ("UTExportedTypeDeclarations", "CFBundleName"):
        if item in expected:
            fields.append(item)
    if not expected.get("CFBundleDocumentTypes"):
        raise BuildError("missing project type")
    for key in fields:
        if type(actual.get(key)) is not type(expected.get(key)) or actual.get(key) != expected.get(key):
            raise BuildError("built identity mismatch: " + key)
    if actual.get("CFBundleIdentifier") != cfg["bundleID"] or actual.get("CFBundleExecutable") != cfg["productName"]:
        raise BuildError("built bundle or executable identity mismatch")


def _ordinary_cache(root: Path, cfg: dict[str, str], run_root: Path) -> tuple[Path, Any, dict[str, Any]]:
    """One exclusively leased cache per project/toolchain/configuration/purpose."""
    if "buildCacheRoot" not in cfg:
        return run_root / "DerivedData", None, {"mode": "isolated-legacy"}
    cache_root = _absolute(cfg["buildCacheRoot"], "buildCacheRoot")
    _reject_symlink_ancestors(cache_root, "build cache")
    if _overlap(cache_root, root) or _overlap(cache_root, run_root):
        raise BuildError("build cache must be outside source and receipt run")
    toolchain = subprocess.check_output(["xcodebuild", "-version"]).decode().strip()
    sdk = subprocess.check_output(["xcrun", "--sdk", "macosx", "--show-sdk-build-version"]).decode().strip()
    common = subprocess.check_output(["git", "-C", str(root), "rev-parse", "--path-format=absolute", "--git-common-dir"]).decode().strip()
    debug_archive = "archivePath" in cfg and cfg["configuration"] == "Debug"
    identity = {"schemaVersion": 1, "project": common, "scheme": "D", "purpose": "ordinary-app",
                "configuration": cfg["configuration"], "architecture": "macOS-default" if debug_archive else "arm64", "toolchain": toolchain,
                "developerDirectory": os.environ.get("DEVELOPER_DIR") or subprocess.check_output(["xcode-select", "-p"]).decode().strip(),
                "sdk": sdk, "bundleID": cfg["bundleID"], "signingTeam": cfg["signingTeam"]}
    # Preserve the existing default preview lease while isolating renamed and store products.
    if cfg.get("channel", "preview") != "preview" or cfg.get("productName", DEFAULT_PRODUCT_NAME) != DEFAULT_PRODUCT_NAME:
        identity.update(channel=cfg.get("channel", "preview"), productName=cfg.get("productName", DEFAULT_PRODUCT_NAME))
    key = hashlib.sha256(json.dumps(identity, sort_keys=True).encode()).hexdigest()[:24]
    cache = cache_root / ("ordinary-" + cfg["configuration"].lower() + "-" + key)
    _reject_symlink_ancestors(cache, "build cache")
    cache.mkdir(parents=True, exist_ok=True)
    lock = (cache / ".lease").open("a+")
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        owner = cache / "owner.json"
        if owner.exists():
            if json.loads(owner.read_text()) != identity: raise BuildError("cache ownership differs")
        else:
            if set(p.name for p in cache.iterdir()) != {".lease"}: raise BuildError("refusing to adopt an unregistered cache")
            with owner.open("x") as handle: json.dump(identity, handle, indent=2)
        derived = cache / "DerivedData"
        products = derived / "Build/Products"
        if products.exists(): _reject_test_artifacts(products)
        return derived, lock, {"mode": "owned-reusable", "identity": identity, "path": str(derived), "key": key}
    except BaseException:
        lock.close(); raise


def _finish_app_stage(stage: Path, report: dict[str, Any]) -> None:
    """Finder can add metadata after exclusive publication. Never remove unknown files."""
    try:
        stage.rmdir()
    except OSError as exc:
        if (exc.errno != errno.ENOTEMPTY or not report.get("finalApp")
                or {path.name for path in stage.iterdir()} != {".DS_Store"}
                or not stat.S_ISREG((stage / ".DS_Store").lstat().st_mode)):
            raise
        report["retainedFinderMetadataStage"] = str(stage)


def _execute_prepared(config_path: Path, run_root: Path, timeout: float) -> tuple[dict[str, Any], Path]:
    """Current seven-engine path. Signed by Xcode, never mutate signed inputs."""
    cfg = _read_json(config_path, "prepared build configuration")
    keys = {"sourceRoot", "productionCommit", "deliveryCommit", "preparedResources", "signingConfig",
            "sourcePackages", "packageCache", "configuration", "bundleID", "outputApp", "signingTeam"}
    optional = {"buildCacheRoot", "buildBudgetReference", "archivePath", "channel", "productName", "displayName"}
    if not isinstance(cfg, dict) or not keys.issubset(cfg) or set(cfg) - keys - optional:
        raise BuildError("prepared configuration fields differ from the fixed schema")
    if any(not isinstance(value, str) or not value for value in cfg.values()):
        raise BuildError("prepared configuration values must be non-empty strings")
    if cfg["configuration"] not in {"Debug", "Release"}:
        raise BuildError("configuration must be Debug or Release")
    if re.fullmatch(r"[A-Za-z0-9.-]+", cfg["bundleID"]) is None:
        raise BuildError("invalid bundle ID")
    root = _absolute(cfg["sourceRoot"], "sourceRoot")
    if root.resolve() != Path(__file__).resolve().parents[1]:
        raise BuildError("sourceRoot must own this build entry point")
    identity = _prepared_source(root, cfg["productionCommit"], cfg["deliveryCommit"])
    settings = _prepared_settings(root, cfg)
    channel = cfg.setdefault("channel", "preview")
    product = cfg["productName"] = settings["D_PRODUCT_FILE_NAME"]
    app_name = product + ".app"
    resources = _absolute(cfg["preparedResources"], "preparedResources")
    signing = _absolute(cfg["signingConfig"], "signingConfig")
    output = _absolute(cfg["outputApp"], "outputApp")
    if output.suffix != ".app" or os.path.lexists(output) or os.path.lexists(run_root):
        raise BuildError("run root and output App must be new, unoccupied paths")
    protected_paths = [root, resources, signing, config_path,
                       _absolute(cfg["sourcePackages"], "sourcePackages"), _absolute(cfg["packageCache"], "packageCache")]
    for path in protected_paths + [run_root, output]:
        _reject_symlink_ancestors(path, "prepared build path")
    for path in protected_paths:
        if not path.exists(): raise BuildError("protected input missing: " + str(path))
    for path in [run_root, output]:
        if not path.parent.is_dir(): raise BuildError("output parent must already exist: " + str(path.parent))
        for protected in protected_paths:
            if _overlap(path, protected): raise BuildError("build/output path overlaps protected input")
    if _overlap(run_root, output): raise BuildError("build root and published App overlap")
    if re.fullmatch(r"[A-Z0-9]{10}", cfg["signingTeam"]) is None: raise BuildError("invalid expected signing team")
    spec = importlib.util.spec_from_file_location("d_prepared_resources", root / "scripts/prepare-development-resources.py")
    if spec is None or spec.loader is None: raise BuildError("resource validator missing")
    core = importlib.util.module_from_spec(spec); spec.loader.exec_module(core)
    release = cfg["configuration"] == "Release"
    scan = core.ReleaseArchitectures(collect_universal=True) if release else None
    try:
        original = manifest = core.validate_prepared(resources, inspect_macho=scan)
    except core.ResourceError as exc:
        raise BuildError(str(exc)) from exc
    qa = (release and channel == "preview" and
          cfg["bundleID"] == "first-test.D.preview.extqav" + identity["production"][:8])
    if cfg["bundleID"].startswith("first-test.D.preview.extqav") and not qa:
        raise BuildError("invalid isolated QA identity")
    private = core.trial_processes(root)
    shipping = core.shipping_processes(root)
    selected = _check_signed_providers(core, root, manifest, private, required=qa)
    # A signed recipe pins its own entry point and every dependency, including
    # providers shared across engines. Validate those against their actual roots.
    _check_signed_providers(core, root, manifest, shipping, required=True)
    _validate_providers(root, manifest, release=release, selected=selected)
    stable = {k: v for k, v in manifest["engines"].items() if k not in private and k not in shipping}
    _validate_shared_providers(root, {"engines": stable}, core.ENGINE_CONTRACTS)
    resource_digest = hashlib.sha256(json.dumps(manifest, sort_keys=True).encode()).hexdigest()
    signing_digest = _sha256(signing)
    info = _prepared_info(root / "D/Info.plist", identity["production"], identity["delivery"],
                          channel=channel, settings=settings)
    if channel == "preview":
        info["DProductInputSHA256"] = identity["productSHA256"]
        info["DBuildConfiguration"] = cfg["configuration"]
    run_root.mkdir()
    info_path = run_root / "Candidate-Info.plist"
    xcconfig = run_root / "Candidate.xcconfig"
    # Reject control characters/config expansion instead of interpolating arbitrary
    # input as xcconfig source. Paths may contain spaces.
    for value in [str(signing), str(resources), str(info_path)]:
        if any(c in value for c in ['\n', '\r', '"', '$']): raise BuildError("unsafe xcconfig path")
    if "buildCacheRoot" in cfg:
        cache_root = _absolute(cfg["buildCacheRoot"], "buildCacheRoot")
        if any(_overlap(cache_root, path) for path in protected_paths + [output, run_root]):
            raise BuildError("cache overlaps protected inputs or candidate output")
    derived, cache_lease, cache_report = _ordinary_cache(root, cfg, run_root)
    archive = _absolute(cfg["archivePath"], "archivePath") if "archivePath" in cfg else None
    if archive is not None:
        _reject_symlink_ancestors(archive, "archive")
        if ((channel == "store" and archive.suffix != ".xcarchive")
                or archive.exists() or not archive.parent.is_dir()
                or any(_overlap(archive, x) for x in protected_paths + [derived, output, run_root])):
            if cache_lease: cache_lease.close()
            raise BuildError("Archive must be a new, independent path with an existing parent (.xcarchive for store)")
    command = ["xcodebuild", "-workspace", str(root / "D.xcworkspace"), "-scheme", "D",
               "-configuration", cfg["configuration"], "-destination", "generic/platform=macOS" if archive else "platform=macOS,arch=arm64",
               "-derivedDataPath", str(derived), "-clonedSourcePackagesDirPath", cfg["sourcePackages"],
               "-packageCachePath", cfg["packageCache"], "-disableAutomaticPackageResolution", "-skipPackageUpdates",
               "-onlyUsePackageVersionsFromResolvedFile", "-xcconfig", str(xcconfig)]
    if release:
        command.append("ARCHS=arm64")
        if channel == "preview" and cfg["bundleID"] == "first-test.D.preview.extqav" + identity["production"][:8]:
            command.append("SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) D_EXTENSION_QA")
    command += ["-archivePath", str(archive), "archive"] if archive else ["build"]
    report = {"mode": "prepared-resources", "preparedResources": str(resources), **identity, "resourceManifestSHA256": resource_digest,
              "channel": channel, "productName": product, "displayName": info["CFBundleDisplayName"],
              "buildLabel": info["DBuildLabel"], "bundleVersion": info["CFBundleVersion"], "signingConfigSHA256": signing_digest,
              "configuration": cfg["configuration"], "bundleID": cfg["bundleID"], "runtimeVerification": "not-run", "stages": [],
              "cache": cache_report, "archive": str(archive) if archive else None}
    report_path = run_root / "build-report.json"
    release_stage = None
    try:
        _, report["sourceVolumeAvailableBytes"] = core.space_identity(root)
        if report["sourceVolumeAvailableBytes"] < 60_000_000_000:
            raise BuildError("less than 60 GB available on the development volume")
        resource_size = core.tree_size(resources)
        source_size = core.tree_size(root / "Packages")
        package_size = core.tree_size(Path(cfg["sourcePackages"]))
        existing_size = core.tree_size(derived)["bytes"] if derived.exists() else 0
        reference_size = core.tree_size(_absolute(cfg["buildBudgetReference"], "buildBudgetReference"))["bytes"] if "buildBudgetReference" in cfg else 0
        # Conservative peak: measured prior cache or a source-derived cold compile
        # allowance, plus independently budgeted resource staging/publication.
        # This is an estimate, not a promise that the compiler cannot exceed it.
        compile_peak = max(existing_size, reference_size, 16 * (source_size["bytes"] + package_size["bytes"]))
        app_estimate = resource_size["bytes"] + 4 * source_size["bytes"]
        allocations = [(derived, {"compileAndLinkPeak": compile_peak, "resourceStaging": resource_size["bytes"]}),
                       (output, {"publicationFallback": app_estimate, "metadata": resource_size["entries"] * 8192})]
        exclusions = _release_exclusions(original) if release else {}
        if scan and (scan.universal or exclusions or _offline_exclusions(original)):
            allocations.append((run_root, {"releaseCopy": resource_size["bytes"], "metadata": resource_size["entries"] * 8192,
                                           "thinOutput": max(((resources / p).stat().st_size for p in scan.universal), default=0)}))
        if archive: allocations.append((archive, {"archiveApp": app_estimate, "symbols": max(source_size["bytes"] * 4, existing_size // 4)}))
        report["capacityPreflight"] = core.require_space(allocations)
        report["capacityBasis"] = {"measuredCacheBytes": existing_size, "referenceCacheBytes": reference_size,
                                   "sourceBytes": source_size["bytes"], "packageBytes": package_size["bytes"], "compileFactor": 16}
        if scan and (scan.universal or exclusions or _offline_exclusions(original)):
            release_stage = Path(tempfile.mkdtemp(prefix="release-", dir=run_root))
            report["releaseCopy"] = _copy_prepared_app(
                core, resources / core.ENGINE_DIRECTORY, release_stage / core.ENGINE_DIRECTORY,
                run_root, timeout, report["stages"], prefix="copy-release-engines-")
            manifest = _thin_release_engines(core, release_stage, original, scan.universal)
            report["excludedTestResources"] = {k: sorted(v) for k, v in exclusions.items()}
            offline = _offline_exclusions(original)
            report["excludedOfflineResources"] = {k: sorted(v) for k, v in offline.items()}
            report["thinnedResources"] = sorted(map(str, _without_excluded_slices(scan.universal, offline)))
            report["originalResourceManifestSHA256"] = resource_digest
            report["resourceManifestSHA256"] = hashlib.sha256(
                json.dumps(manifest, sort_keys=True).encode()).hexdigest()
        if channel == "preview":
            info["DResourceManifestSHA256"] = report["resourceManifestSHA256"]
        info_path.write_bytes(plistlib.dumps(info))
        store_signing = ""
        if channel == "store":
            store_signing = ('CODE_SIGN_STYLE = Manual\n'
                             f'DEVELOPMENT_TEAM = {cfg["signingTeam"]}\n')
        xcconfig.write_text(f'#include "{signing}"\nD_DEVELOPMENT_RESOURCES = {release_stage or resources}\n'
                            f'{store_signing}D_PRODUCT_FILE_NAME = {product}\nD_DISPLAY_NAME = {info["CFBundleDisplayName"]}\n'
                            f'CURRENT_PROJECT_VERSION = {info["CFBundleVersion"]}\n'
                            f'PRODUCT_BUNDLE_IDENTIFIER = {cfg["bundleID"]}\nINFOPLIST_FILE = {info_path}\n')
        environment = dict(os.environ)
        if channel == "store":
            environment.update(NETWORK_RESTRICTING_ENVIRONMENT, GIT_ALLOW_PROTOCOL="file")
        _run_stage("prepared-xcodebuild", command, environment, run_root / "xcodebuild.log", timeout, report["stages"])
        if _prepared_source(root, identity["production"], identity["delivery"]) != identity or _sha256(signing) != signing_digest:
            raise BuildError("source or signing input changed during build")
        if core.validate_prepared(resources) != original: raise BuildError("prepared resources changed during build")
        if release_stage:
            shutil.rmtree(release_stage)
            release_stage = None
        products = archive / "Products/Applications" if archive else derived / "Build/Products" / cfg["configuration"]
        built = products / app_name
        executable = _candidate_executable(built, product)
        _reject_test_artifacts(built)
        built_info = (built / "Contents/Info.plist").read_bytes()
        _verify_built_info(plistlib.loads(built_info), info, cfg)
        engines = built / "Contents/Resources/Engines"
        if {p.name for p in engines.iterdir()} != set(manifest["engines"]): raise BuildError("packaged engine set mismatch")
        for name, expected in manifest["engines"].items():
            if core.inspect_engine(engines / name, name) != expected: raise BuildError("packaged engine inventory mismatch: " + name)
        report["zeroModelWeights"] = core.check_zero_weights(built)
        native = _check_candidate_payload(core, built, release, product)
        if release:
            report["arm64MachOCount"] = len(native)
        subprocess.run(["codesign", "--verify", "--deep", "--strict", str(built)], check=True)
        signature = subprocess.check_output(["codesign", "-dvv", str(built)], stderr=subprocess.STDOUT).decode()
        if ("Authority=Apple Development:" not in signature or "Signature=adhoc" in signature or
                "TeamIdentifier=" + cfg["signingTeam"] + "\n" not in signature):
            raise BuildError("candidate is not signed by the expected Apple Development team")
        entitlements = subprocess.check_output(["codesign", "-d", "--entitlements", ":-", str(built)], stderr=subprocess.DEVNULL)
        if plistlib.loads(entitlements).get("com.apple.security.app-sandbox") is not True:
            raise BuildError("candidate sandbox entitlement missing")
        report["signingTeam"] = cfg["signingTeam"]
        executable_digest = _sha256(executable)
        # Never replace a running or existing bundle. The desktop alias is updated
        # separately after normal quit and native acceptance by the Lead.
        if os.path.lexists(output): raise BuildError("output appeared during build")
        stage_parent = Path(tempfile.mkdtemp(prefix=".d-candidate-", dir=output.parent))
        staged_app = stage_parent / app_name
        try:
            report["publicationCopy"] = _copy_prepared_app(core, built, staged_app, run_root, timeout, report["stages"])
            _reject_test_artifacts(staged_app)
            if _check_candidate_payload(core, staged_app, release, product) != native:
                raise BuildError("copied Release Mach-O inventory differs")
            subprocess.run(["codesign", "--verify", "--deep", "--strict", str(staged_app)], check=True)
            if release:
                # Check every staged Release against both source indexes before publication.
                for catalog_path in ("Backends/MLX/Sources/DMLXBackend/Resources/engine-catalog.json",
                                     "Packages/UI/Sources/DWorkbench/Models/Resources/declared-engine-index.json"):
                    source_index = root / catalog_path
                    indexes = list((staged_app / "Contents/Resources").rglob(source_index.name))
                    if len(indexes) != 1 or _sha256(indexes[0]) != _sha256(source_index):
                        raise BuildError("extension catalog differs from source")
                subprocess.run([sys.executable, "-B", str(root / "scripts/check-release-scope.py"),
                                str(staged_app), *(["--store-commit", cfg["productionCommit"]]
                                                   if channel == "store" else [])], cwd=root, check=True)
            if ((staged_app / "Contents/Info.plist").read_bytes() != built_info
                    or (built / "Contents/Info.plist").read_bytes() != built_info
                    or _sha256(_candidate_executable(staged_app, product)) != executable_digest):
                raise BuildError("copied candidate identity differs")
            core._publish_exclusive(staged_app, output)
            report["finalApp"] = str(output)
        finally:
            # Only this invocation's exclusively-created, unpublished staging.
            if any(stage.get("cleanupIncomplete") for stage in report["stages"] if stage["name"].startswith("copy-signed-app")):
                report["retainedUnpublishedStage"] = str(stage_parent)
            else:
                if staged_app.exists(): shutil.rmtree(staged_app)
                _finish_app_stage(stage_parent, report)
        if _sha256(_candidate_executable(output, product)) != executable_digest:
            raise BuildError("published executable identity differs")
        report.update(status="packaged", finalApp=str(output), executableSHA256=executable_digest)
    except (Exception, KeyboardInterrupt) as error:
        report.update(status="cancelled" if isinstance(error, (Cancelled, KeyboardInterrupt)) else "failed", error=str(error))
        if report.get("finalApp") and output.is_dir(): report["retainedPublishedApp"] = str(output)
        message = str(error)
        try:
            report_path.write_text(json.dumps(report, indent=2) + "\n")
        except OSError as receipt_error:
            message += "; receipt write failed: " + str(receipt_error)
        if report.get("retainedPublishedApp"): message += "; signed App retained at " + str(output)
        if isinstance(error, (Cancelled, KeyboardInterrupt)): raise Cancelled(message) from error
        raise BuildError(message) from error
    finally:
        if cache_lease: cache_lease.close()
        if release_stage and release_stage.exists() and not any(stage.get("cleanupIncomplete") for stage in report["stages"]):
            shutil.rmtree(release_stage)
    try:
        report_path.write_text(json.dumps(report, indent=2) + "\n")
    except OSError as error:
        raise BuildError(f"signed App retained at {output}; receipt write failed: {error}") from error
    return report, report_path


def _write_retention(path: Path, value: dict[str, Any]) -> None:
    # Only the receipt is replaced; candidate publication remains exclusive.
    descriptor, name = tempfile.mkstemp(prefix=".d-retention-", dir=path.parent)
    temporary = Path(name)
    try:
        with os.fdopen(descriptor, "w") as handle:
            json.dump(value, handle, indent=2); handle.flush(); os.fsync(handle.fileno())
        os.replace(temporary, path)
    finally:
        if temporary.exists(): temporary.unlink()


def _validate_retained_app(app: Path, identity: dict[str, Any] | None) -> None:
    """Qualify a rollback without granting ownership of a manual App."""
    if not app.is_absolute() or ".." in app.parts or app.suffix != ".app":
        raise BuildError("invalid retained App path")
    _reject_symlink_ancestors(app, "retained App")
    _directory(app, "retained App")
    info_path = app / "Contents/Info.plist"
    _reject_symlink_ancestors(info_path, "retained App identity")
    _regular(info_path, "retained App identity")
    info = plistlib.loads(info_path.read_bytes())
    if (not info.get("DSourceCommit") or not info.get("DResourceManifestSHA256")
            or info.get("DDeliveryChannel", "local-preview") != "local-preview"):
        raise BuildError("retained App lacks source/resource identity")
    product = _product_name(info.get("CFBundleExecutable", DEFAULT_PRODUCT_NAME))
    executable = _candidate_executable(app, product)
    if identity is not None:
        report_path = _absolute(identity["report"], "retained App report")
        _reject_symlink_ancestors(report_path, "retained App report")
        report = _read_json(report_path, "retained App report")
        if (report.get("mode") != "prepared-resources" or report.get("status") != "packaged"
                or report.get("channel", "preview") != "preview"
                or report.get("finalApp") != str(app) or report.get("production") != identity["production"]
                or report.get("executableSHA256") != identity["executableSHA256"]
                or report.get("productName", DEFAULT_PRODUCT_NAME) != product
                or identity.get("productName", DEFAULT_PRODUCT_NAME) != product):
            raise BuildError("retained App report changed")
        if "channel" in report or "productName" in identity:
            fields = {"productName": "CFBundleExecutable", "bundleID": "CFBundleIdentifier",
                      "displayName": "CFBundleDisplayName", "delivery": "DDeliveryCommit",
                      "productSHA256": "DProductInputSHA256", "configuration": "DBuildConfiguration",
                      "buildLabel": "DBuildLabel", "bundleVersion": "CFBundleVersion"}
            if (report.get("channel") != "preview" or info.get("DDeliveryChannel") != "local-preview"
                    or any(not report.get(k) or report[k] != info.get(v) for k, v in fields.items())):
                raise BuildError("retained preview metadata changed")
        if (info.get("DSourceCommit") != identity["production"]
                or info.get("DResourceManifestSHA256") != report.get("resourceManifestSHA256")
                or _sha256(executable) != identity["executableSHA256"]):
            raise BuildError("retained App changed")
    subprocess.run(["codesign", "--verify", "--deep", "--strict", str(app)], check=True, capture_output=True)


def accept_generated_candidate(report_path: Path, retention_path: Path) -> dict[str, Any]:
    """Explicit post-acceptance retirement, never run after build failure.

    CurrentD keeps current/fallback/named counterexamples. Only Apps previously
    registered by this entry point can retire; unknown/manual directories stay.
    This does not change the desktop alias or quit an application.
    """
    _reject_symlink_ancestors(report_path, "candidate report")
    _reject_symlink_ancestors(retention_path, "retention receipt")
    report = _read_json(report_path, "candidate report")
    if (report.get("mode") != "prepared-resources" or report.get("status") != "packaged"
            or report.get("channel", "preview") != "preview"):
        raise BuildError("only a successfully packaged preview can be accepted")
    app = _absolute(report["finalApp"], "candidate")
    if not app.is_relative_to(retention_path.parent) or app.suffix != ".app":
        raise BuildError("candidate must be under the retention receipt's CurrentD directory")
    record = {"report": str(report_path), "production": report["production"],
              "executableSHA256": report["executableSHA256"]}
    if "channel" in report:
        record["productName"] = _product_name(report.get("productName"))
    _validate_retained_app(app, record)
    value = _read_json(retention_path, "retention receipt") if retention_path.exists() else {
        "version": 1, "current": None, "fallback": None, "protected": [], "owned": {}}
    if set(value) != {"version", "current", "fallback", "protected", "owned"} or value["version"] != 1:
        raise BuildError("invalid retention receipt schema")
    if not isinstance(value["owned"], dict) or not isinstance(value["protected"], list):
        raise BuildError("invalid retention receipt entries")
    # An unavailable current must never displace the last usable rollback.
    # Manual references are checked, but only previously owned Apps may retire.
    candidates = [value["fallback"]] if value["current"] == str(app) else [value["current"], value["fallback"]]
    validation_issues = []
    fallback = None
    for raw in dict.fromkeys(path for path in candidates if path and path != str(app)):
        try:
            _validate_retained_app(Path(raw), value["owned"].get(raw))
            fallback = raw
            break
        except (OSError, ValueError, KeyError, TypeError, BuildError, subprocess.CalledProcessError) as error:
            validation_issues.append({"path": raw, "reason": str(error)})
    value["current"] = str(app)
    value["fallback"] = fallback
    retirement_paused = bool(validation_issues) or fallback is None
    value["owned"][str(app)] = record
    keep = {value["current"], value["fallback"], *value["protected"]}
    pending = [path for path in value["owned"] if path not in keep]
    _write_retention(retention_path, value)  # Register the new candidate before retirement.
    result: dict[str, Any] = {"current": value["current"], "fallback": value["fallback"], "deleted": [], "skipped": [],
                              "fallbackValidation": validation_issues, "retirementPaused": retirement_paused}
    for raw in pending:
        if retirement_paused:
            result["skipped"].append({"path": raw, "reason": "retirement paused until rollback protection is verified"})
            continue
        old = Path(raw); identity = value["owned"][raw]
        try:
            if not old.is_relative_to(retention_path.parent) or old.suffix != ".app": raise BuildError("outside owned App scope")
            _reject_symlink_ancestors(old, "retirement candidate")
            if any(Path(protected).is_relative_to(old) or old.is_relative_to(Path(protected)) for protected in keep if protected):
                raise BuildError("overlaps a protected candidate")
            if not old.exists():
                del value["owned"][raw]; continue
            _validate_retained_app(old, identity)
            occupied = subprocess.run(["/usr/sbin/lsof", "-nP", "-t", "+D", str(old)], capture_output=True)
            if occupied.returncode != 1 or occupied.stdout or occupied.stderr:
                raise BuildError("App is open or occupancy could not be established")
            shutil.rmtree(old)
            del value["owned"][raw]; result["deleted"].append(raw)
            _write_retention(retention_path, value)
        except (OSError, ValueError, KeyError, TypeError, BuildError, subprocess.CalledProcessError) as error:
            result["skipped"].append({"path": raw, "reason": str(error)})
    _write_retention(retention_path, value)
    _write_retention(report_path.parent / "candidate-acceptance.json", result)
    return result


def parse_arguments(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--prepared-resources", action="store_true", help="use the current guarded Xcode/prepared engine path")
    parser.add_argument("--config", help="absolute path to a schemaVersion 1 local JSON config")
    parser.add_argument("--run-root", help="absolute path that must not already exist")
    parser.add_argument("--timeout-per-stage", type=float, default=3600.0)
    parser.add_argument("--accept-built-report", help="accept a verified candidate after native checks; retire only registered superseded Apps")
    parser.add_argument("--retention-file", help="CurrentD receipt with current/fallback and explicit protected App paths")
    args = parser.parse_args(argv)
    if args.accept_built_report:
        if not args.retention_file or args.config or args.run_root: parser.error("acceptance requires only report and retention file")
    elif not args.config or not args.run_root: parser.error("build requires --config and --run-root")
    if not (args.timeout_per_stage > 0 and args.timeout_per_stage <= 24 * 60 * 60):
        parser.error("--timeout-per-stage must be greater than 0 and no more than 86400 seconds")
    return args


def main(argv: list[str] | None = None) -> int:
    def request_cancellation(signum: int, _frame: Any) -> None:
        raise Cancelled(f"received cancellation signal {signum}")

    signal.signal(signal.SIGTERM, request_cancellation)
    try:
        args = parse_arguments(sys.argv[1:] if argv is None else argv)
        if args.accept_built_report:
            result = accept_generated_candidate(_absolute(args.accept_built_report, "--accept-built-report"),
                                                _absolute(args.retention_file, "--retention-file"))
            _safe_message(sys.stdout, result)
            return 0
        config_path = _absolute(args.config, "--config")
        run_root = _absolute(args.run_root, "--run-root")
        if args.prepared_resources:
            report, report_path = _execute_prepared(config_path, run_root, args.timeout_per_stage)
        else:
            preflight = _preflight(config_path, run_root)
            report, report_path = _execute(preflight, config_path, run_root, args.timeout_per_stage)
    except Cancelled as error:
        # Cleanup has completed. Keep repeated cancellation from replacing the
        # promised 130 status during Python's short interpreter-shutdown window.
        signal.signal(signal.SIGINT, signal.SIG_IGN)
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        _safe_message(sys.stderr, {"status": "cancelled", "error": str(error), "runtimeVerification": "not-run"})
        return 130
    except (BuildError, OSError, shutil.Error, UnicodeError) as error:
        _safe_message(sys.stderr, {"status": "failed", "error": str(error), "runtimeVerification": "not-run"})
        return 2
    summary = {
        "status": report["status"],
        "runtimeVerification": report["runtimeVerification"],
        "finalApp": report["finalApp"],
        "report": str(report_path),
    }
    if _safe_message(sys.stdout, summary):
        return 0
    _safe_message(sys.stderr, {
        "status": "failed",
        "error": "stdout summary write failed after the on-disk packaged report was written",
        "finalApp": report["finalApp"],
        "onDiskReport": str(report_path),
        "onDiskReportStatus": "written",
        "runtimeVerification": "not-run",
    })
    return 2


if __name__ == "__main__":
    raise SystemExit(main())
