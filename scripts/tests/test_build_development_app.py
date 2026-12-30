#!/usr/bin/env python3
"""Synthetic CPU-only tests for build-development-app orchestration."""

from __future__ import annotations

import hashlib
import importlib.util
import json
import os
from pathlib import Path
import plistlib
import shutil
import signal
import subprocess
import tempfile
import time
import unittest
from unittest import mock


REPOSITORY = Path(__file__).resolve().parents[2]
TARGET = REPOSITORY / "scripts/build-development-app.py"
BUILD_LOCAL = REPOSITORY / "scripts/build-local.sh"
INTERPRETER = Path(os.environ.get("D_MB_TEST_PYTHON", os.sys.executable))
SOURCE_HEAD = "a" * 40
PIN_REVISION = "b" * 40
IDENTITY = "c" * 40
TOKENIZER_CONTENTS = {
    "special_tokens_map.json": b"synthetic-special-tokens\n",
    "spiece.model": b"synthetic-spiece\n",
    "tokenizer.json": b"synthetic-tokenizer\n",
    "tokenizer_config.json": b"synthetic-tokenizer-config\n",
}
TOKENIZER_DIGESTS = {name: hashlib.sha256(value).hexdigest() for name, value in TOKENIZER_CONTENTS.items()}


FAKE_BUILD_LOCAL = r'''#!/bin/bash
set -euo pipefail
printf 'build-local\n' >> "$FAKE_TRACE"
derived=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --derived-data-path) derived="$2"; shift 2 ;;
    --source-packages-path|--log-path) shift 2 ;;
    --offline) shift ;;
    *) exit 90 ;;
  esac
done
if [[ "${FAKE_STAGE:-}" == "build-fail" ]]; then exit 11; fi
if [[ "${FAKE_STAGE:-}" == "timeout" || "${FAKE_STAGE:-}" == "cancel" || "${FAKE_STAGE:-}" == "repeat-cancel" ]]; then
  "$FAKE_NATIVE_PYTHON" -c 'import signal,time; signal.signal(signal.SIGTERM, signal.SIG_IGN); time.sleep(30)' &
  child=$!
  printf '%s\n' "$child" > "$FAKE_CHILD_PID"
  wait "$child"
fi
if [[ "${FAKE_STAGE:-}" == "leader-first" || "${FAKE_STAGE:-}" == "held-pipes" ]]; then
  "$FAKE_NATIVE_PYTHON" -c 'import signal,time; signal.signal(signal.SIGTERM, signal.SIG_IGN); time.sleep(30)' &
  child=$!
  printf '%s\n' "$child" > "$FAKE_CHILD_PID"
  exit 0
fi
if [[ "${FAKE_STAGE:-}" != "missing-build-output" ]]; then
  mkdir -p "$derived/Build/Products/Debug/D.app/Contents/Resources"
fi
'''


FAKE_PACKAGER = """#!/usr/bin/env python3
TOKENIZER_DIGESTS = %r
REQUIRED_DISTRIBUTIONS = {"mlx": "0.31.1", "mlx-metal": "0.31.1", "numpy": "2.4.3", "tokenizers": "0.22.2", "ftfy": "6.3.1", "wcwidth": "0.8.3"}
REQUIRED_PACKAGES = ("mlx", "numpy", "tokenizers", "ftfy", "wcwidth")
VIDEO_SCRIPTS = ("d_video_run.py", "d_video_model.py", "d_video_prepare.py")
MODEL_DECLARATION = "wan21.json"
TOKENIZERS_LICENSE_SHA256 = %r
""" % (TOKENIZER_DIGESTS, hashlib.sha256(b"synthetic-tokenizers-license\n").hexdigest()) + r'''
import argparse
import json
import os
from pathlib import Path
import shutil
import sys

name = Path(__file__).name
trace = Path(os.environ["FAKE_TRACE"])

def manifest(kind):
    return {"schemaVersion": 1, "kind": kind, "files": []}

def write_manifest(root, engine, kind):
    target = root / "Contents/Resources" / engine
    target.mkdir(parents=True, exist_ok=True)
    (target / "engine.json").write_text(json.dumps(manifest(kind)) + "\n", encoding="utf-8")

if name == "package_audio_app.py":
    parser = argparse.ArgumentParser()
    parser.add_argument("--app", required=True)
    parser.add_argument("--python-root", required=True)
    parser.add_argument("--sa3-site-packages", required=True)
    parser.add_argument("--mrt2-site-packages", required=True)
    parser.add_argument("--identity", required=True)
    parser.add_argument("--output", required=True)
    args = parser.parse_args()
    with trace.open("a", encoding="utf-8") as handle: handle.write("package-audio-app\n")
    if os.environ.get("FAKE_STAGE") == "audio-fail": sys.exit(12)
    if os.environ.get("USE_SHARED_HELPER") == "1":
        sys.path.insert(0, os.environ["REAL_AUDIO_PACKAGING"])
        import package_audio_app as shared
        shared._run_command([os.environ["FAKE_NATIVE_COMMAND"]], timeout=1)
    output = Path(args.output)
    output.mkdir()
    write_manifest(output, "AudioEngine.dengine", "d-audio-engine")
    write_manifest(output, "MRT2MusicEngine.dengine", "d-mrt2-engine")
    print(json.dumps({"status": "packaged", "output": str(output), "engines": ["AudioEngine.dengine", "MRT2MusicEngine.dengine"], "runtimeVerification": "not-run"}))
elif name == "prepare_video_engine.py":
    parser = argparse.ArgumentParser()
    for option in ("python-root", "site-packages", "video-root", "audio-provider-directory", "tokenizer", "output"):
        parser.add_argument("--" + option, required=True)
    args = parser.parse_args()
    with trace.open("a", encoding="utf-8") as handle: handle.write("prepare-video-engine\n")
    if os.environ.get("FAKE_STAGE") == "video-prepare-fail": sys.exit(13)
    output = Path(args.output)
    output.mkdir()
    (output / "engine.json").write_text(json.dumps(manifest("d-video-engine")) + "\n", encoding="utf-8")
else:
    parser = argparse.ArgumentParser()
    for option in ("app", "engine", "identity", "output", "report"):
        parser.add_argument("--" + option, required=True)
    args = parser.parse_args()
    with trace.open("a", encoding="utf-8") as handle: handle.write("package-video-app\n")
    if os.environ.get("FAKE_STAGE") == "video-package-fail": sys.exit(14)
    output = Path(args.output)
    output.mkdir()
    for engine, kind in (("AudioEngine.dengine", "d-audio-engine"), ("MRT2MusicEngine.dengine", "d-mrt2-engine"), ("VideoEngine.dengine", "d-video-engine")):
        write_manifest(output, engine, kind)
    report = {"status": "packaged", "output": str(output), "engine": "VideoEngine.dengine", "runtimeVerification": "not-run"}
    Path(args.report).write_text(json.dumps(report) + "\n", encoding="utf-8")
    mutation = os.environ.get("MUTATE_SOURCE_PATH")
    if mutation:
        Path(mutation).write_text("changed during packaging\n", encoding="utf-8")
    if os.environ.get("MAKE_REPORT_DIRECTORY_READ_ONLY") == "1":
        Path(args.report).parent.chmod(0o500)
    if os.environ.get("COLLIDE_WRAPPER_REPORT") == "1":
        (output.parents[1] / "evidence/build-development-report.json").mkdir()
    print(json.dumps(report))
'''


FAKE_GIT = f'''#!/bin/bash
case "$*" in
  *"checkouts/dependency rev-parse --git-dir"*) printf '%s\\n' "${{FAKE_GIT_DIR:-.git}}" ;;
  *"checkouts/dependency rev-parse --git-common-dir"*) printf '%s\\n' "${{FAKE_COMMON_DIR:-.git}}" ;;
  *"checkouts/dependency status --porcelain=v1 -z --untracked-files=all"*)
    if [[ -n "${{FAKE_CHECKOUT_DIRTY:-}}" ]]; then printf ' M dirty\\0'; fi ;;
  *"checkouts/dependency rev-parse HEAD"*) printf '{PIN_REVISION}\\n' ;;
  *"rev-parse HEAD"*) printf '{SOURCE_HEAD}\\n' ;;
  *"status --porcelain=v1 -z --untracked-files=all"*)
    if [[ -n "${{FAKE_TRACKED:-}}" ]]; then printf ' M %s\\0' "$FAKE_TRACKED"; fi
    if [[ -n "${{FAKE_UNTRACKED:-}}" ]]; then printf '?? %s\\0' "$FAKE_UNTRACKED"; fi ;;
  *"ls-files -s -z"*)
    if [[ -n "${{FAKE_TRACKED:-}}" ]]; then printf '100644 {PIN_REVISION} 0\\t%s\\0' "$FAKE_TRACKED"; fi ;;
  *"diff --name-only -z --no-ext-diff"*)
    if [[ -n "${{FAKE_TRACKED:-}}" ]]; then printf '%s\\0' "$FAKE_TRACKED"; fi ;;
  *"ls-files --others --exclude-standard -z"*)
    if [[ -n "${{FAKE_UNTRACKED:-}}" ]]; then printf '%s\\0' "$FAKE_UNTRACKED"; fi ;;
  *"--version"*) printf 'git version synthetic\\n' ;;
  *) printf 'unexpected fake git arguments: %s\\n' "$*" >&2; exit 81 ;;
esac
'''


FAKE_XCODEBUILD = '''#!/bin/bash
if [[ "$*" == "-version" ]]; then
  printf 'Xcode synthetic\nBuild version synthetic\n'
else
  exit 82
fi
'''

FAKE_PREPARE_ENGINE = '''#!/usr/bin/env python3
REQUIRED_PACKAGES = ("mlx", "numpy", "sentencepiece")
REQUIRED_DISTRIBUTIONS = ("mlx", "mlx_metal", "numpy", "sentencepiece")
'''

FAKE_PREPARE_MRT2 = '''#!/usr/bin/env python3
DISTRIBUTIONS = {"mlx": "0.31.1", "mlx_metal": "0.31.1", "numpy": "2.3.5", "sentencepiece": "0.2.2", "ai_edge_litert": "2.2.0"}
PACKAGES = ("mlx", "numpy", "sentencepiece", "ai_edge_litert")
MODULE = ("d_audio_mrt2_backend.py",)
PROVIDERS = ("d_mrt2_export.py", "d_audio_mrt2_contract.py", "d_audio_access.py", "d_audio_contract.py")
'''


def _write_executable(path: Path, content: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(content, encoding="utf-8")
    path.chmod(0o755)


def _digest(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def _tree_digest(root: Path) -> str:
    digest = hashlib.sha256()
    for path in sorted(root.rglob("*")):
        relative = path.relative_to(root).as_posix().encode("utf-8")
        digest.update(len(relative).to_bytes(8, "big"))
        digest.update(relative)
        if path.is_file() and not path.is_symlink():
            digest.update(path.read_bytes())
    return digest.hexdigest()


def _load_coordinator(path: Path, name: str):
    spec = importlib.util.spec_from_file_location(name, path)
    if spec is None or spec.loader is None:
        raise RuntimeError(f"cannot load coordinator test target: {path}")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def _actual_git(arguments: list[str], *, cwd: Path | None = None) -> subprocess.CompletedProcess[str]:
    environment = os.environ.copy()
    environment.update({
        "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_CONFIG_GLOBAL": "/dev/null",
        "GIT_TERMINAL_PROMPT": "0",
    })
    return subprocess.run(
        ["/Applications/Xcode.app/Contents/Developer/usr/bin/git", *arguments],
        cwd=cwd,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        check=False,
        timeout=10,
        env=environment,
    )


class _FailingReportFile:
    def __init__(self, wrapped, phase: str) -> None:
        self.wrapped = wrapped
        self.phase = phase

    def __enter__(self):
        return self

    def __exit__(self, exception_type, exception, traceback) -> bool:
        return self.wrapped.__exit__(exception_type, exception, traceback)

    def write(self, payload):
        if self.phase == "write":
            raise OSError("synthetic report write failure")
        return self.wrapped.write(payload)

    def flush(self) -> None:
        if self.phase == "flush":
            raise OSError("synthetic report flush failure")
        self.wrapped.flush()

    def fileno(self) -> int:
        return self.wrapped.fileno()


def _known_pid_is_alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    return True


def _assert_known_pid_gone(test: unittest.TestCase, pid_path: Path) -> None:
    pid = int(pid_path.read_text().strip())
    deadline = time.monotonic() + 2
    while _known_pid_is_alive(pid) and time.monotonic() < deadline:
        time.sleep(0.02)
    try:
        test.assertFalse(_known_pid_is_alive(pid), f"owned fixture child {pid} is still alive")
    finally:
        if _known_pid_is_alive(pid):
            os.kill(pid, signal.SIGKILL)


def _make_stdout_read_only() -> None:
    descriptor = os.open(os.devnull, os.O_RDONLY)
    try:
        os.dup2(descriptor, 1)
    finally:
        os.close(descriptor)


def _make_stdout_read_only_and_close_stderr() -> None:
    _make_stdout_read_only()
    os.close(2)


class Fixture:
    def __init__(self, root: Path) -> None:
        self.root = root
        self.source = root / "源 source"
        self.run = root / "运行 output"
        self.trace = root / "trace.txt"
        self.child_pid = root / "child.pid"
        scripts = self.source / "scripts"
        scripts.mkdir(parents=True)
        shutil.copy2(TARGET, scripts / TARGET.name)
        _write_executable(scripts / "build-local.sh", FAKE_BUILD_LOCAL)
        (self.source / "Backends/Audio/Python").mkdir(parents=True)
        audio_packaging = self.source / "Backends/Audio/Packaging"
        video_packaging = self.source / "Backends/Video/Packaging"
        video_packaging.mkdir(parents=True)
        audio_packaging.mkdir(parents=True)
        _write_executable(audio_packaging / "package_audio_app.py", FAKE_PACKAGER)
        _write_executable(audio_packaging / "prepare_engine.py", FAKE_PREPARE_ENGINE)
        _write_executable(audio_packaging / "prepare_mrt2_engine.py", FAKE_PREPARE_MRT2)
        _write_executable(video_packaging / "prepare_video_engine.py", FAKE_PACKAGER)
        _write_executable(video_packaging / "package_video_app.py", FAKE_PACKAGER)
        license_path = video_packaging / "Licenses/tokenizers-0.22.2-LICENSE.txt"
        license_path.parent.mkdir()
        license_path.write_bytes(b"synthetic-tokenizers-license\n")

        lock = self.source / "D.xcworkspace/xcshareddata/swiftpm/Package.resolved"
        lock.parent.mkdir(parents=True)
        lock.write_text(json.dumps({
            "version": 3,
            "pins": [{
                "identity": "dependency",
                "kind": "remoteSourceControl",
                "location": "https://invalid.example/dependency",
                "state": {"revision": PIN_REVISION, "version": "1.0.0"},
            }],
        }), encoding="utf-8")

        self.developer = root / "Fake Xcode.app/Contents/Developer"
        _write_executable(self.developer / "usr/bin/git", FAKE_GIT)
        _write_executable(self.developer / "usr/bin/xcodebuild", FAKE_XCODEBUILD)
        self.template = root / "locked packages"
        (self.template / "checkouts/dependency/.git").mkdir(parents=True)

        python_root = root / "python"
        _write_executable(python_root / "bin/python3.12", "#!/bin/bash\nexit 0\n")
        (python_root / "lib/python3.12/encodings").mkdir(parents=True)
        (python_root / "lib/python3.12/LICENSE.txt").write_text("synthetic Python license\n", encoding="utf-8")
        (python_root / "lib/python3.12/encodings/__init__.py").write_text("# synthetic\n", encoding="utf-8")
        (python_root / "protected.txt").write_text("python", encoding="utf-8")

        sa3 = root / "sa3"
        for name in ("mlx", "numpy", "sentencepiece"):
            (sa3 / name).mkdir(parents=True)
        for name in ("mlx", "mlx_metal", "numpy", "sentencepiece"):
            (sa3 / f"{name}-1.0.dist-info").mkdir()

        mrt2 = root / "mrt2"
        mrt_versions = {"mlx": "0.31.1", "mlx_metal": "0.31.1", "numpy": "2.3.5", "sentencepiece": "0.2.2", "ai_edge_litert": "2.2.0"}
        for name in ("mlx", "numpy", "sentencepiece", "ai_edge_litert"):
            (mrt2 / name).mkdir(parents=True)
        for name, version in mrt_versions.items():
            distribution = mrt2 / f"{name}-{version}.dist-info"
            distribution.mkdir()
            distribution_name = name.replace("_", "-")
            (distribution / "METADATA").write_text(
                f"Name: {distribution_name}\nVersion: {version}\n", encoding="utf-8"
            )
        (mrt2 / "protected.txt").write_text("mrt2", encoding="utf-8")

        video = root / "video"
        video_versions = {"mlx": "0.31.1", "mlx-metal": "0.31.1", "numpy": "2.4.3", "tokenizers": "0.22.2", "ftfy": "6.3.1", "wcwidth": "0.8.3"}
        for name in ("mlx", "numpy", "tokenizers", "ftfy", "wcwidth"):
            (video / name).mkdir(parents=True)
        for name, version in video_versions.items():
            stem = name.replace("-", "_")
            distribution = video / f"{stem}-{version}.dist-info"
            distribution.mkdir()
            (distribution / "METADATA").write_text(f"Name: {name}\nVersion: {version}\n", encoding="utf-8")
            (distribution / "LICENSE.txt").write_text("synthetic license\n", encoding="utf-8")
        (video / "protected.txt").write_text("video", encoding="utf-8")

        tokenizer = root / "tokenizer"
        tokenizer.mkdir()
        for name, content in TOKENIZER_CONTENTS.items():
            (tokenizer / name).write_bytes(content)
        (tokenizer / "protected.txt").write_text("tokenizer", encoding="utf-8")

        module = self.source / "Engines/mlx.audio.mrt2/Python"
        module.mkdir(parents=True)
        (module / "d_audio_mrt2_backend.py").write_text("# synthetic engine\n", encoding="utf-8")
        diffusion = self.source / "Engines/mlx.audio.sa3/Python"
        diffusion.mkdir(parents=True)
        for name in ("d_audio_backend.py", "d_audio_sa3.py"):
            (diffusion / name).write_text("# synthetic engine\n", encoding="utf-8")
        providers = self.source / "Backends/Audio/Python"
        for name in (
            "d_audio_contract.py",
            "d_mrt2_export.py", "d_audio_mrt2_contract.py", "d_audio_access.py",
        ):
            (providers / name).write_text("# synthetic provider\n", encoding="utf-8")
        (self.source / "Vendor/stable-audio3-mlx").mkdir(parents=True)
        (self.source / "Backends/Audio/MRT2Vendor").mkdir(parents=True)
        audio_models = self.source / "Backends/Audio/Models"
        audio_models.mkdir(parents=True)
        (audio_models / "mrt2-small.json").write_text("{}\n", encoding="utf-8")
        video_python = self.source / "Engines/mlx.video.wan21/Python"
        video_python.mkdir(parents=True)
        for name in ("d_video_run.py", "d_video_model.py", "d_video_prepare.py"):
            (video_python / name).write_text("# synthetic provider\n", encoding="utf-8")
        (self.source / "Engines/mlx.video.wan21/Vendor/wan21").mkdir(parents=True)
        video_models = self.source / "Engines/mlx.video.wan21/Models"
        video_models.mkdir()
        (video_models / "wan21.json").write_text(json.dumps({
            "schemaVersion": 1,
            "repository": "Wan-AI/Wan2.1-T2V-1.3B",
            "revision": "37ec512624d61f7aa208f7ea8140a131f93afc9a",
            "profile": "wan21-t2v-1.3b-bf16-v1",
            "precision": {
                "text": "BF16",
                "diffusion": "BF16 with original FP32 time/head/modulation/norm tensors",
                "vae": "F32",
            },
        }) + "\n", encoding="utf-8")
        self.signing = root / "existing signing.xcconfig"
        self.signing.write_text("DEVELOPMENT_TEAM = SYNTHETIC\n", encoding="utf-8")
        self.config = root / "本机 config.json"
        self.config_value = {
            "schemaVersion": 1,
            "developerDirectory": str(self.developer),
            "signingConfig": str(self.signing),
            "signingIdentity": IDENTITY,
            "pythonRoot": str(root / "python"),
            "sa3SitePackages": str(root / "sa3"),
            "mrt2SitePackages": str(root / "mrt2"),
            "videoSitePackages": str(root / "video"),
            "tokenizerDirectory": str(root / "tokenizer"),
            "sourcePackagesTemplate": str(self.template),
        }
        self.write_config()

    def write_config(self) -> None:
        self.config.write_text(json.dumps(self.config_value, ensure_ascii=False), encoding="utf-8")

    def environment(self, **values: str) -> dict[str, str]:
        environment = os.environ.copy()
        environment.update({
            "PYTHONDONTWRITEBYTECODE": "1",
            "D_MB_TEST_PYTHON": str(INTERPRETER),
            "FAKE_TRACE": str(self.trace),
            "FAKE_CHILD_PID": str(self.child_pid),
            "FAKE_NATIVE_PYTHON": str(INTERPRETER),
            "REAL_AUDIO_PACKAGING": str(REPOSITORY / "Backends/Audio/Packaging"),
        })
        environment.update(values)
        return environment

    def command(self, *, timeout: float = 5.0) -> list[str]:
        return [
            str(INTERPRETER), "-B", str(self.source / "scripts/build-development-app.py"),
            "--config", str(self.config), "--run-root", str(self.run),
            "--timeout-per-stage", str(timeout),
        ]

    def run_command(self, *, timeout: float = 5.0, **environment: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            self.command(timeout=timeout),
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            check=False,
            timeout=15,
            env=self.environment(**environment),
        )


class ReleaseResourceTests(unittest.TestCase):
    def test_trim_pinned_sources_preserves_runtime_hashes_weights_and_patches(self):
        mod = _load_coordinator(TARGET, "nested_source_inventory")
        core = _load_coordinator(TARGET.parent / "prepare-development-resources.py", "source_inventory_core")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve() / "Engines" / "fixture"
            rel = "model-manifests/fixture.json"
            manifest = root / rel
            manifest.parent.mkdir(parents=True)
            keep = {"path": "core.py", "sha256": "a" * 64, "size": 28}
            test = {"path": "core_test.py", "sha256": "b" * 64, "size": 15}
            original = dict(sourceFiles=[keep, test], files=[{"path": "weights.test"}],
                            sourcePatches=[{"path": keep["path"]}], sourceRevision="abc")
            def stage(data):
                manifest.write_text(json.dumps(data))
                rows = {"vendor/" + p["path"]: dict(sha256=p["sha256"], sizeBytes=p["size"])
                        for p in [keep, test]}
                rows[rel] = dict(sha256=mod._sha256(manifest), sizeBytes=manifest.stat().st_size)
                mod._trim_source_inventories(core, root, rows, {"vendor/core_test.py"})
                return rows[rel]
            row = stage(original)
            self.assertEqual(json.loads(manifest.read_bytes()), dict(original, sourceFiles=[keep]))
            self.assertEqual(row, dict(sha256=mod._sha256(manifest), sizeBytes=manifest.stat().st_size))
            for sources in ([keep], [keep, keep], [test, dict(keep, size=29)], [keep, dict(test, sha256="c"*64)]):
                with self.assertRaises(mod.BuildError):
                    stage(dict(original, sourceFiles=sources))
            with self.assertRaises(mod.BuildError):
                stage(dict(original, sourcePatches=[{"path": test["path"]}]))

    def test_one_consumer_cannot_bundle_a_stale_shared_provider(self):
        mod = _load_coordinator(TARGET, "shared_providers")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            source = root / "Backends/Audio/Python/d_audio_contract.py"
            source.parent.mkdir(parents=True)
            source.write_bytes(b"current")
            key = "provider/d_audio_contract.py"
            required = {k: {"required": [key]} for k in ("first", "second")}
            engines = {k: {"files": [{"path": key, "sha256": hashlib.sha256(b"current").hexdigest()}]}
                       for k in required}
            manifest = {"engines": engines}
            mod._validate_shared_providers(root, manifest, required)
            shadow = root / "Engines/sample/Python" / source.name
            shadow.parent.mkdir(parents=True)
            shadow.write_bytes(source.read_bytes())
            with self.assertRaisesRegex(mod.BuildError, "ambiguous"):
                mod._validate_shared_providers(root, manifest, required)
            shadow.unlink()
            source.unlink()
            with self.assertRaises(mod.BuildError):
                mod._validate_shared_providers(root, {"engines": {"first": engines["first"]}}, required)
            source.write_bytes(b"current")
            engines["second"]["files"][0]["sha256"] = hashlib.sha256(b"previous").hexdigest()
            with self.assertRaisesRegex(mod.BuildError, "stale in second"):
                mod._validate_shared_providers(root, manifest, required)

    def test_migrated_provider_is_complete_and_belongs_to_one_engine(self):
        mod = _load_coordinator(TARGET, "migrated_engines")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            engine = root / "Engines" / "example"
            source = engine / "Python"
            source.mkdir(parents=True)
            (engine / "engine.json").write_text('{"mode":"subprocess"}')
            rows = []
            for name in ("run.py", "prepare.py"):
                (source / name).write_text(name)
                rows.append({"path": "provider/" + name, "sha256": hashlib.sha256(name.encode()).hexdigest()})
            def check(first, second):
                mod._validate_providers(root, {"engines": {"a": {"files": first}, "b": {"files": second}}})
            check(rows, [])
            with self.assertRaises(mod.BuildError):
                check(rows[:1], rows[1:])
            with self.assertRaises(mod.BuildError):
                check(rows, rows)
            (source / "run.py").write_text("updated")
            with self.assertRaises(mod.BuildError):
                check(rows, [])

    def test_release_omits_private_providers_and_rejects_accidental_staging(self):
        mod = _load_coordinator(TARGET, "release_providers")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            for name, paths, private in (("stable", ["shared.py", "model.py"], False),
                                          ("trial", ["shared.py", "trial.py"], True)):
                engine = root / "Engines" / name
                (engine / "Python").mkdir(parents=True)
                (engine / "engine.json").write_text(json.dumps(dict(mode="subprocess", developmentOnly=private)))
                for path in paths:
                    (engine / "Python" / path).write_text(path)
            def check(*names, release=True):
                files = [dict(path="provider/" + n, sha256=hashlib.sha256(n.encode()).hexdigest()) for n in names]
                mod._validate_providers(root, {"engines": {"a": {"files": files}}}, release=release)
            check("shared.py", "model.py")
            check("shared.py", "model.py", "trial.py", release=False)
            with self.assertRaises(mod.BuildError):
                check("shared.py", "model.py", "trial.py")
            with self.assertRaises(mod.BuildError):
                check("shared.py", "model.py", release=False)
            with self.assertRaises(mod.BuildError):
                check("model.py")

    def test_source_paths_require_real_members(self):
        mod = _load_coordinator(TARGET, "source_paths")
        self.assertEqual(mod._nul_paths(b"one\0two\0", "stage"), [b"one", b"two"])
        with self.assertRaises(mod.BuildError):
            mod._nul_paths(b"one\0\0", "stage")

    def test_stats_modules_remain_executable_and_any_inventory_change_disables_pruning(self):
        mod = _load_coordinator(TARGET, "statistics")
        engine = "SingingEngine.dengine"
        files = ["scipy/stats/_bws_test.py", "scipy/stats/_page_trend_test.py",
                 "scipy/tests/test_fixture.py", "torch/_inductor/test_operators.py"]
        rows = [{"path": mod._SITE + "/" + part, "sha256": "b" * 64} for part in files]
        inventory = {"files": rows}
        manifest = {"engines": {engine: inventory}}
        mod._REVIEWED_TESTS[engine] = mod._test_digest(inventory)
        self.assertEqual(mod._release_exclusions(manifest), {engine: {r["path"] for r in rows[2:]}})
        for row in rows:
            row["sha256"] = "a" * 64
            self.assertEqual(mod._release_exclusions(manifest), {})
            row["sha256"] = "b" * 64

    def test_reviewed_consumers_are_rewritten_only_in_staging_and_reject_drift(self):
        mod = _load_coordinator(TARGET, "release_consumers")
        for name, drops in mod._REVIEWED_DROPS.items():
            with self.subTest(name=name), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp).resolve() / "engines" / name
                rows = {rel: {} for rel in drops}
                by_engine = {"VideoEngine.dengine": mod._TORCH_EDITS,
                             "SingingEngine.dengine": mod._TORCH_EDITS,
                             "ACEMusicEngine.dengine": mod._ACE_EDITS}
                edits = by_engine[name]
                for key, changes in edits.items():
                    rel = mod._SITE + "/" + key
                    path = root / rel
                    path.parent.mkdir(parents=True, exist_ok=True)
                    data = b"".join(old for old, _ in changes)
                    path.write_bytes(data)
                    rows[rel] = {"sha256": hashlib.sha256(data).hexdigest()}
                with self.assertRaises(mod.BuildError):
                    mod._edit_test_imports(root, name, rows, set())
                mod._edit_test_imports(root, name, rows, drops)
                for key, changes in edits.items():
                    rel = mod._SITE + "/" + key
                    data = (root / rel).read_bytes()
                    self.assertEqual(data, b"".join(new for _, new in changes))
                    self.assertEqual(rows[rel]["sha256"], hashlib.sha256(data).hexdigest())
                with self.assertRaisesRegex(mod.BuildError, "drift"):
                    mod._edit_test_imports(root, name, rows, drops)

    def test_offline_filter_requires_identical_inputs_and_keeps_nonempty_parents(self):
        import hashlib
        import json
        mod = _load_coordinator(TARGET, "offline_filter")
        prefix = "python/lib/python3.12/"
        rel = prefix + "site-packages/hf_xet/bin.so"
        inventory = {"files": [{"path": rel, "sha256": "a"*64},
                               {"path": prefix + "site-packages/pipeline/x.py", "sha256": "b"*64}]}
        digest = hashlib.sha256(json.dumps([(rel, "a"*64)], separators=(",", ":")).encode()).hexdigest()
        data = {"engines": {"stub": inventory}}
        self.assertEqual(mod._offline_exclusions(data), {})
        with mock.patch.object(mod, "_REVIEWED_OFFLINE", {"stub": [mod._test_digest(inventory), digest]}):
            self.assertEqual(mod._offline_exclusions(data), {"stub": {rel}})
            path = mod.Path("Engines/stub") / rel
            self.assertEqual(mod._without_excluded_slices({path}, mod._offline_exclusions(data)), set())
            inventory["files"][1]["sha256"] = "c"*64
            self.assertEqual(mod._offline_exclusions(data), {})
            inventory["files"][1]["sha256"] = "b"*64
            inventory["files"].append({"path": "new_runner.py", "sha256": "d"*64})
            self.assertEqual(mod._offline_exclusions(data), {})
            inventory["files"].pop()
            inventory["symlinks"] = ["new-link"]
            self.assertEqual(mod._offline_exclusions(data), {})
            inventory.pop("symlinks")
            inventory["files"][0]["sha256"] = "e"*64
            self.assertEqual(mod._offline_exclusions(data), {})
            inventory["files"][0]["sha256"] = "a"*64
            inventory["files"].append({"path": prefix+"ensurepip/__init__.py", "sha256": "b"*64})
            self.assertEqual(mod._offline_exclusions(data), {})
        with tempfile.TemporaryDirectory() as folder:
            root = mod.Path(folder).resolve()
            parent = (root / rel).parent
            parent.mkdir(parents=True)
            sibling = parent.parent/"other"
            sibling.write_bytes(b"keep")
            inventory["directories"] = [d.relative_to(root).as_posix() for d in (root / rel).parents if root in d.parents]
            mod._prune_offline_folders(root, inventory, {rel})
            self.assertFalse(parent.exists())
            self.assertEqual(sibling.read_bytes(), b"keep")

    def test_private_release_filter_rejects_drift_and_retains_runtime_imports(self):
        mod = _load_coordinator(TARGET, "release_filter")
        prefix = "python/lib/python3.12/site-packages/"
        item = {"path": prefix + "networkx/tests/test_tree.py", "sha256": "a"*64}
        rows = [item] + [{"path": prefix + n, "sha256": "b"*64}
                         for n in ("torch/_inductor/test_operators.py", "accelerate/commands/test.py",
                                   "accelerate/test_utils/scripts/test_ops.py",
                                   "accelerate/test_utils/scripts/test_script.py",
                                   "accelerate/test_utils/scripts/test_sync.py",
                                   "torch/_inductor/lowering.py", "networkx/tests/LICENSE")]
        data = {"engines": {"example": {"files": rows}}}
        self.assertEqual(mod._release_exclusions(data), {})
        expected = mod._test_digest(data["engines"]["example"])
        with mock.patch.object(mod, "_REVIEWED_TESTS", {"example": expected}):
            self.assertEqual(mod._release_exclusions(data), {"example": {item["path"]}})
            rows[-2]["sha256"] = "f"*64
            self.assertEqual(mod._release_exclusions(data), {})
            rows[-2]["sha256"] = "b"*64
            item["sha256"] = "c"*64
            self.assertEqual(mod._release_exclusions(data), {})


class BuildDevelopmentAppTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        value = os.environ.get("D_MB_TEST_TMP_ROOT")
        if not value:
            raise RuntimeError("D_MB_TEST_TMP_ROOT is required")
        cls.output_root = Path(value)
        if not cls.output_root.is_absolute() or not cls.output_root.is_dir():
            raise RuntimeError("D_MB_TEST_TMP_ROOT must be an existing absolute directory")

    def setUp(self) -> None:
        self.case = Path(tempfile.mkdtemp(prefix="d-mb-build1-", dir=self.output_root))

    def tearDown(self) -> None:
        shutil.rmtree(self.case)

    def fixture(self, name: str = "中文 and spaces") -> Fixture:
        root = self.case / name
        root.mkdir()
        return Fixture(root)

    def test_success_runs_four_stages_and_reports_three_manifests(self) -> None:
        fixture = self.fixture()
        # The obsolete inner lock must not control the outer workspace build.
        inner = fixture.source / "D.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
        inner.parent.mkdir(parents=True, exist_ok=True)
        inner.write_text('{"pins": []}', encoding="utf-8")
        protected = {
            path: _digest(path)
            for path in (
                fixture.config,
                fixture.signing,
                fixture.root / "python/protected.txt",
                fixture.root / "video/mlx-0.31.1.dist-info/METADATA",
            )
        }
        result = fixture.run_command()
        self.assertEqual(result.returncode, 0, result.stderr)
        summary = json.loads(result.stdout)
        self.assertEqual(summary["status"], "packaged")
        self.assertEqual(summary["runtimeVerification"], "not-run")
        self.assertEqual(fixture.trace.read_text().splitlines(), [
            "build-local", "package-audio-app", "prepare-video-engine", "package-video-app",
        ])
        report = json.loads((fixture.run / "evidence/build-development-report.json").read_text())
        self.assertEqual(report["status"], "packaged")
        self.assertEqual(set(report["engineManifests"]), {
            "AudioEngine.dengine", "MRT2MusicEngine.dengine", "VideoEngine.dengine",
        })
        self.assertEqual(report["source"]["head"], SOURCE_HEAD)
        self.assertTrue(report["protectedInputsUnchanged"])
        self.assertTrue((fixture.run / "output/D Development.app").is_dir())
        self.assertEqual(protected, {path: _digest(path) for path in protected})

    def test_config_schema_types_missing_and_unknown_are_rejected(self) -> None:
        mutations = (
            lambda value: value.update(schemaVersion="1"),
            lambda value: value.pop("pythonRoot"),
            lambda value: value.update(unexpected="value"),
            lambda value: value.update(videoSitePackages=7),
        )
        for index, mutate in enumerate(mutations):
            with self.subTest(index=index):
                fixture = self.fixture(f"config-{index}")
                mutate(fixture.config_value)
                fixture.write_config()
                result = fixture.run_command()
                self.assertEqual(result.returncode, 2)
                self.assertIn('"status": "failed"', result.stderr)
                self.assertFalse(fixture.trace.exists())

    def test_missing_tool_and_missing_checkpoint_stop_before_later_stages(self) -> None:
        missing = self.fixture("missing-tool")
        (missing.developer / "usr/bin/xcodebuild").unlink()
        result = missing.run_command()
        self.assertEqual(result.returncode, 2)
        self.assertIn("xcodebuild is missing", result.stderr)
        self.assertFalse(missing.trace.exists())

        checkpoint = self.fixture("missing-checkpoint")
        result = checkpoint.run_command(FAKE_STAGE="missing-build-output")
        self.assertEqual(result.returncode, 2)
        self.assertEqual(checkpoint.trace.read_text().splitlines(), ["build-local"])

    def test_existing_overlap_and_symlink_run_roots_are_rejected(self) -> None:
        existing = self.fixture("existing")
        existing.run.mkdir()
        self.assertEqual(existing.run_command().returncode, 2)

        overlap = self.fixture("overlap")
        overlap.run = overlap.root / "python/new-run"
        self.assertEqual(overlap.run_command().returncode, 2)

        linked = self.fixture("linked")
        target = linked.root / "link-target"
        target.mkdir()
        linked.run.symlink_to(target, target_is_directory=True)
        self.assertEqual(linked.run_command().returncode, 2)
        self.assertFalse(existing.trace.exists())
        self.assertFalse(overlap.trace.exists())
        self.assertFalse(linked.trace.exists())

    def test_each_stage_failure_prevents_following_stages(self) -> None:
        expectations = {
            "build-fail": ["build-local"],
            "audio-fail": ["build-local", "package-audio-app"],
            "video-prepare-fail": ["build-local", "package-audio-app", "prepare-video-engine"],
            "video-package-fail": ["build-local", "package-audio-app", "prepare-video-engine", "package-video-app"],
        }
        for stage, trace in expectations.items():
            with self.subTest(stage=stage):
                fixture = self.fixture(stage)
                result = fixture.run_command(FAKE_STAGE=stage)
                self.assertEqual(result.returncode, 2)
                self.assertEqual(fixture.trace.read_text().splitlines(), trace)
                report = json.loads((fixture.run / "evidence/build-development-report.json").read_text())
                self.assertEqual(report["status"], "failed")
                self.assertEqual(report["stages"][-1]["status"], "failed")

    def test_timeout_and_cancel_reap_owned_process_group(self) -> None:
        timeout_fixture = self.fixture("timeout")
        result = timeout_fixture.run_command(timeout=0.2, FAKE_STAGE="timeout")
        self.assertEqual(result.returncode, 2)
        report = json.loads((timeout_fixture.run / "evidence/build-development-report.json").read_text())
        self.assertEqual(report["stages"][0]["status"], "timed-out")
        self.assertFalse(report["stages"][0]["cleanupIncomplete"])
        _assert_known_pid_gone(self, timeout_fixture.child_pid)

        cancel_fixture = self.fixture("cancel")
        process = subprocess.Popen(
            cancel_fixture.command(timeout=10),
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            env=cancel_fixture.environment(FAKE_STAGE="cancel"),
        )
        deadline = time.monotonic() + 5
        while not cancel_fixture.child_pid.exists() and time.monotonic() < deadline:
            time.sleep(0.02)
        self.assertTrue(cancel_fixture.child_pid.exists())
        process.send_signal(signal.SIGTERM)
        stdout, stderr = process.communicate(timeout=10)
        self.assertEqual(process.returncode, 130, (stdout, stderr))
        report = json.loads((cancel_fixture.run / "evidence/build-development-report.json").read_text())
        self.assertEqual(report["status"], "cancelled")
        self.assertEqual(report["stages"][0]["status"], "cancelled")
        self.assertFalse(report["stages"][0]["cleanupIncomplete"])
        _assert_known_pid_gone(self, cancel_fixture.child_pid)

    def test_leader_first_and_held_output_children_are_drained_before_next_stage(self) -> None:
        for stage in ("leader-first", "held-pipes"):
            with self.subTest(stage=stage):
                fixture = self.fixture(stage)
                result = fixture.run_command(FAKE_STAGE=stage)
                self.assertEqual(result.returncode, 2, result.stderr)
                self.assertEqual(fixture.trace.read_text().splitlines(), ["build-local"])
                report = json.loads((fixture.run / "evidence/build-development-report.json").read_text())
                self.assertEqual(report["stages"][0]["status"], "abnormal-leftover")
                self.assertTrue(report["stages"][0]["leftoverDetected"])
                self.assertFalse(report["stages"][0]["cleanupIncomplete"])
                _assert_known_pid_gone(self, fixture.child_pid)

    def test_repeated_cancellation_is_bounded_and_drains_known_child(self) -> None:
        fixture = self.fixture("repeat-cancel")
        process = subprocess.Popen(
            fixture.command(timeout=10),
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            env=fixture.environment(FAKE_STAGE="repeat-cancel"),
        )
        deadline = time.monotonic() + 5
        while not fixture.child_pid.exists() and time.monotonic() < deadline:
            time.sleep(0.02)
        self.assertTrue(fixture.child_pid.exists())
        process.send_signal(signal.SIGTERM)
        time.sleep(0.05)
        process.send_signal(signal.SIGTERM)
        stdout, stderr = process.communicate(timeout=10)
        self.assertEqual(process.returncode, 130, (stdout, stderr))
        _assert_known_pid_gone(self, fixture.child_pid)

    def test_shared_audio_helper_supervised_and_standalone_drain_fake_native_child(self) -> None:
        fixture = self.fixture("shared-helper-supervised")
        native = fixture.root / "fake-native"
        _write_executable(native, '''#!/bin/bash
"$FAKE_NATIVE_PYTHON" -c 'import signal,time; signal.signal(signal.SIGTERM, signal.SIG_IGN); time.sleep(30)' &
printf '%s\n' "$!" > "$FAKE_CHILD_PID"
exit 0
''')
        result = fixture.run_command(
            USE_SHARED_HELPER="1",
            FAKE_NATIVE_COMMAND=str(native),
        )
        self.assertEqual(result.returncode, 2, result.stderr)
        self.assertEqual(fixture.trace.read_text().splitlines(), ["build-local", "package-audio-app"])
        report = json.loads((fixture.run / "evidence/build-development-report.json").read_text())
        self.assertEqual(report["stages"][1]["status"], "abnormal-leftover")
        _assert_known_pid_gone(self, fixture.child_pid)

        standalone = self.fixture("shared-helper-standalone")
        native = standalone.root / "fake-native"
        _write_executable(native, '''#!/bin/bash
"$FAKE_NATIVE_PYTHON" -c 'import signal,time; signal.signal(signal.SIGTERM, signal.SIG_IGN); time.sleep(30)' &
printf '%s\n' "$!" > "$FAKE_CHILD_PID"
exit 0
''')
        harness = standalone.root / "helper-harness.py"
        harness.write_text('''import os, sys
sys.path.insert(0, os.environ["REAL_AUDIO_PACKAGING"])
import package_audio_app
try:
    package_audio_app._run_command([os.environ["FAKE_NATIVE_COMMAND"]], timeout=1)
except package_audio_app.PackagingError as error:
    print(error, file=sys.stderr)
    raise SystemExit(2)
raise SystemExit(0)
''', encoding="utf-8")
        result = subprocess.run(
            [str(INTERPRETER), "-B", str(harness)],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            check=False,
            timeout=10,
            env=standalone.environment(FAKE_NATIVE_COMMAND=str(native)),
        )
        self.assertEqual(result.returncode, 2, result.stderr)
        self.assertIn("left processes", result.stderr)
        _assert_known_pid_gone(self, standalone.child_pid)

    def test_shared_audio_helper_cancellation_restores_handler_and_drains_in_both_modes(self) -> None:
        native_text = '''#!/bin/bash
printf '%s\n' "$$" > "$FAKE_CHILD_PID"
exec "$FAKE_NATIVE_PYTHON" -c 'import signal,time; signal.signal(signal.SIGTERM, signal.SIG_IGN); time.sleep(30)'
'''
        supervised = self.fixture("shared-helper-supervised-cancel")
        native = supervised.root / "fake-native-hang"
        _write_executable(native, native_text)
        process = subprocess.Popen(
            supervised.command(timeout=10),
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            env=supervised.environment(USE_SHARED_HELPER="1", FAKE_NATIVE_COMMAND=str(native)),
        )
        deadline = time.monotonic() + 5
        while not supervised.child_pid.exists() and time.monotonic() < deadline:
            time.sleep(0.02)
        self.assertTrue(supervised.child_pid.exists())
        process.send_signal(signal.SIGTERM)
        stdout, stderr = process.communicate(timeout=10)
        self.assertEqual(process.returncode, 130, (stdout, stderr))
        _assert_known_pid_gone(self, supervised.child_pid)

        standalone = self.fixture("shared-helper-standalone-cancel")
        native = standalone.root / "fake-native-hang"
        _write_executable(native, native_text)
        receipt = standalone.root / "handler-restored.txt"
        harness = standalone.root / "helper-cancel-harness.py"
        harness.write_text('''import os, signal, sys
sys.path.insert(0, os.environ["REAL_AUDIO_PACKAGING"])
import package_audio_app
before = signal.getsignal(signal.SIGTERM)
try:
    package_audio_app._run_command([os.environ["FAKE_NATIVE_COMMAND"]], timeout=10)
except KeyboardInterrupt:
    restored = signal.getsignal(signal.SIGTERM) == before
    open(os.environ["HANDLER_RECEIPT"], "w", encoding="utf-8").write(str(restored))
    raise SystemExit(130)
raise SystemExit(1)
''', encoding="utf-8")
        process = subprocess.Popen(
            [str(INTERPRETER), "-B", str(harness)],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            env=standalone.environment(FAKE_NATIVE_COMMAND=str(native), HANDLER_RECEIPT=str(receipt)),
        )
        deadline = time.monotonic() + 5
        while not standalone.child_pid.exists() and time.monotonic() < deadline:
            time.sleep(0.02)
        self.assertTrue(standalone.child_pid.exists())
        process.send_signal(signal.SIGTERM)
        stdout, stderr = process.communicate(timeout=10)
        self.assertEqual(process.returncode, 130, (stdout, stderr))
        self.assertEqual(receipt.read_text(), "True")
        _assert_known_pid_gone(self, standalone.child_pid)

    def test_report_failure_after_publication_retains_app_and_is_clear(self) -> None:
        fixture = self.fixture()
        result = fixture.run_command(COLLIDE_WRAPPER_REPORT="1")
        self.assertEqual(result.returncode, 2)
        self.assertIn("report failure", result.stderr)
        self.assertIn("packaged App retained", result.stderr)
        self.assertTrue((fixture.run / "output/D Development.app").is_dir())

    def test_locked_checkout_mismatch_fails_before_run_creation(self) -> None:
        fixture = self.fixture()
        lock = fixture.source / "D.xcworkspace/xcshareddata/swiftpm/Package.resolved"
        inner = fixture.source / "D.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
        inner.parent.mkdir(parents=True, exist_ok=True)
        inner.write_bytes(lock.read_bytes())  # valid old lock cannot mask wrong actual lock
        value = json.loads(lock.read_text())
        value["pins"][0]["state"]["revision"] = "d" * 40
        lock.write_text(json.dumps(value), encoding="utf-8")
        result = fixture.run_command()
        self.assertEqual(result.returncode, 2)
        self.assertIn("expected", result.stderr)
        self.assertFalse(fixture.run.exists())

    def test_swiftpm_links_git_storage_and_checkout_cleanliness_are_protected(self) -> None:
        cases = []
        escaping = self.fixture("escaping-link")
        (escaping.root / "outside").mkdir()
        (escaping.template / "repositories").symlink_to("../outside", target_is_directory=True)
        cases.append((escaping, {}, "escapes its root"))

        internal_absolute = self.fixture("internal-absolute-link")
        (internal_absolute.template / "repositories").symlink_to(
            internal_absolute.template / "checkouts", target_is_directory=True
        )
        cases.append((internal_absolute, {}, "absolute symbolic link"))

        broken = self.fixture("broken-link")
        (broken.template / "repositories").symlink_to("missing", target_is_directory=True)
        cases.append((broken, {}, "broken symbolic link"))

        git_redirect = self.fixture("git-redirect")
        shutil.rmtree(git_redirect.template / "checkouts/dependency/.git")
        (git_redirect.template / "checkouts/dependency/.git").write_text("gitdir: /outside\n", encoding="utf-8")
        cases.append((git_redirect, {}, ".git must be"))

        common_redirect = self.fixture("common-redirect")
        (common_redirect.root / "outside-git").mkdir()
        cases.append((common_redirect, {"FAKE_COMMON_DIR": str(common_redirect.root / "outside-git")}, "escapes its private"))

        dirty = self.fixture("dirty-checkout")
        cases.append((dirty, {"FAKE_CHECKOUT_DIRTY": "1"}, "is not clean"))

        for fixture, environment, expected in cases:
            with self.subTest(case=fixture.root.name):
                result = fixture.run_command(**environment)
                self.assertEqual(result.returncode, 2)
                self.assertIn(expected, result.stderr)
                self.assertFalse(fixture.run.exists())
                self.assertFalse(fixture.trace.exists())

        internal = self.fixture("internal-relative-link")
        (internal.template / "repositories").symlink_to("checkouts", target_is_directory=True)
        result = internal.run_command()
        self.assertEqual(result.returncode, 0, result.stderr)
        copied = internal.run / "cache/SourcePackages-App/repositories"
        self.assertTrue(copied.is_symlink())
        self.assertTrue(copied.resolve().is_relative_to(internal.run / "cache/SourcePackages-App"))

    def test_actual_git_alternates_are_resolved_from_objects_directory(self) -> None:
        module = _load_coordinator(TARGET, "build_development_app_alternates_test")
        git = Path("/Applications/Xcode.app/Contents/Developer/usr/bin/git")
        environment = os.environ.copy()
        environment.update(module.NETWORK_RESTRICTING_ENVIRONMENT)

        internal_root = self.case / "actual-git-internal"
        cache = internal_root / "cache"
        checkout = cache / "checkouts/dep"
        pool = cache / "pool"
        checkout.parent.mkdir(parents=True)
        self.assertEqual(_actual_git(["init", str(checkout)]).returncode, 0)
        self.assertEqual(_actual_git(["init", "--bare", str(pool)]).returncode, 0)
        alternates = checkout / ".git/objects/info/alternates"
        alternates.parent.mkdir(parents=True, exist_ok=True)
        alternates.write_text("../../../../pool/objects\n", encoding="utf-8")
        count = _actual_git(["count-objects", "-v"], cwd=checkout)
        self.assertEqual(count.returncode, 0, count.stderr)
        self.assertIn(str(pool / "objects"), count.stdout)
        module._validate_git_storage(checkout, cache, git, environment, "internal alternate")

        external_root = self.case / "actual-git-external"
        cache = external_root / "cache"
        checkout = cache / "checkouts/dep"
        outside = external_root / "outside"
        misleading = cache / "outside/objects"
        checkout.parent.mkdir(parents=True)
        misleading.mkdir(parents=True)
        self.assertEqual(_actual_git(["init", str(checkout)]).returncode, 0)
        self.assertEqual(_actual_git(["init", "--bare", str(outside)]).returncode, 0)
        alternates = checkout / ".git/objects/info/alternates"
        alternates.parent.mkdir(parents=True, exist_ok=True)
        alternates.write_text("../../../../../outside/objects\n", encoding="utf-8")
        count = _actual_git(["count-objects", "-v"], cwd=checkout)
        self.assertEqual(count.returncode, 0, count.stderr)
        self.assertIn(str(outside / "objects"), count.stdout)
        self.assertNotIn(str(misleading), count.stdout)
        with self.assertRaisesRegex(module.BuildError, "escapes SourcePackages"):
            module._validate_git_storage(checkout, cache, git, environment, "external alternate")

    def test_required_runtime_metadata_and_tokenizer_files_fail_before_build(self) -> None:
        removals = (
            ("python", lambda fixture: fixture.root / "python/bin/python3.12"),
            ("sa3", lambda fixture: fixture.root / "sa3/mlx"),
            ("mrt2", lambda fixture: fixture.root / "mrt2/numpy-2.3.5.dist-info/METADATA"),
            ("video", lambda fixture: fixture.root / "video/ftfy-6.3.1.dist-info/METADATA"),
            ("tokenizer", lambda fixture: fixture.root / "tokenizer/tokenizer.json"),
        )
        for name, locate in removals:
            with self.subTest(name=name):
                fixture = self.fixture(f"missing-runtime-{name}")
                path = locate(fixture)
                if path.is_dir():
                    shutil.rmtree(path)
                else:
                    path.unlink()
                result = fixture.run_command()
                self.assertEqual(result.returncode, 2)
                self.assertFalse(fixture.trace.exists())
                self.assertFalse(fixture.run.exists())

    def test_source_snapshot_accepts_unchanged_dirty_content_and_detects_same_path_mutation(self) -> None:
        unchanged = self.fixture("unchanged-dirty")
        dirty = unchanged.source / "tracked.txt"
        dirty.write_text("already dirty\n", encoding="utf-8")
        result = unchanged.run_command(FAKE_TRACKED="tracked.txt")
        self.assertEqual(result.returncode, 0, result.stderr)
        report = json.loads((unchanged.run / "evidence/build-development-report.json").read_text())
        self.assertEqual(report["source"]["snapshot"], report["source"]["finalSnapshot"])
        self.assertEqual(report["source"]["snapshot"]["workingTracked"]["fileCount"], 1)

        changed = self.fixture("changed-same-path")
        dirty = changed.source / "tracked.txt"
        dirty.write_text("already dirty\n", encoding="utf-8")
        result = changed.run_command(FAKE_TRACKED="tracked.txt", MUTATE_SOURCE_PATH=str(dirty))
        self.assertEqual(result.returncode, 2)
        self.assertIn("dirty content changed", result.stderr)
        self.assertTrue((changed.run / "output/D Development.app").is_dir())
        report = json.loads((changed.run / "evidence/build-development-report.json").read_text())
        self.assertNotEqual(report["source"]["snapshot"], report["source"]["finalSnapshot"])

    def test_read_only_stdout_is_exit_two_with_packaged_disk_report_buffered_and_unbuffered(self) -> None:
        for unbuffered in (False, True):
            with self.subTest(unbuffered=unbuffered):
                fixture = self.fixture(f"closed-stdout-{unbuffered}")
                command = fixture.command()
                if unbuffered:
                    command.insert(2, "-u")
                process = subprocess.run(
                    command,
                    stdin=subprocess.DEVNULL,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,
                    text=True,
                    check=False,
                    timeout=15,
                    env=fixture.environment(),
                    preexec_fn=_make_stdout_read_only,
                )
                self.assertEqual(process.returncode, 2, process.stderr)
                self.assertIn("on-disk packaged report was written", process.stderr)
                report = json.loads((fixture.run / "evidence/build-development-report.json").read_text())
                self.assertEqual(report["status"], "packaged")

        unavailable = self.fixture("closed-output-and-error")
        process = subprocess.run(
            unavailable.command(),
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            check=False,
            timeout=15,
            env=unavailable.environment(),
            preexec_fn=_make_stdout_read_only_and_close_stderr,
        )
        self.assertEqual(process.returncode, 2)
        self.assertEqual(process.stderr, "")
        self.assertEqual(
            json.loads((unavailable.run / "evidence/build-development-report.json").read_text())["status"],
            "packaged",
        )

    def test_report_io_failure_after_publication_retains_app(self) -> None:
        fixture = self.fixture("readonly-report-directory")
        result = fixture.run_command(MAKE_REPORT_DIRECTORY_READ_ONLY="1")
        try:
            self.assertEqual(result.returncode, 2)
            self.assertIn("packaged App retained", result.stderr)
            self.assertTrue((fixture.run / "output/D Development.app").is_dir())
        finally:
            (fixture.run / "evidence").chmod(0o700)

    def test_direct_report_write_flush_and_fsync_failures_retain_published_app(self) -> None:
        for phase in ("write", "flush", "fsync"):
            with self.subTest(phase=phase):
                fixture = self.fixture(f"direct-report-{phase}")
                module = _load_coordinator(
                    fixture.source / "scripts/build-development-app.py",
                    f"build_development_app_report_{phase}",
                )
                config_path = module._absolute(str(fixture.config), "--config")
                run_root = module._absolute(str(fixture.run), "--run-root")
                with mock.patch.dict(os.environ, fixture.environment(), clear=True):
                    preflight = module._preflight(config_path, run_root)
                original_inputs = {
                    path: _digest(path)
                    for path in (
                        fixture.config,
                        fixture.signing,
                        fixture.root / "python/protected.txt",
                        fixture.root / "tokenizer/tokenizer.json",
                    )
                }
                final_app = fixture.run / "output/D Development.app"
                published_digest: list[str] = []

                if phase in {"write", "flush"}:
                    real_fdopen = module.os.fdopen
                    call_count = 0

                    def failing_fdopen(descriptor, *args, **kwargs):
                        nonlocal call_count
                        wrapped = real_fdopen(descriptor, *args, **kwargs)
                        call_count += 1
                        if call_count == 1:
                            published_digest.append(_tree_digest(final_app))
                            return _FailingReportFile(wrapped, phase)
                        return wrapped

                    patcher = mock.patch.object(module.os, "fdopen", side_effect=failing_fdopen)
                else:
                    real_fsync = module.os.fsync
                    call_count = 0

                    def failing_fsync(descriptor):
                        nonlocal call_count
                        call_count += 1
                        if call_count == 1:
                            published_digest.append(_tree_digest(final_app))
                            raise OSError("synthetic report fsync failure")
                        return real_fsync(descriptor)

                    patcher = mock.patch.object(module.os, "fsync", side_effect=failing_fsync)

                with mock.patch.dict(os.environ, fixture.environment(), clear=True), patcher:
                    with self.assertRaisesRegex(module.BuildError, "report write/flush/fsync failed"):
                        module._execute(preflight, config_path, run_root, 5)

                self.assertEqual(len(published_digest), 1)
                self.assertTrue(final_app.is_dir())
                self.assertEqual(_tree_digest(final_app), published_digest[0])
                failure_report = json.loads(
                    (fixture.run / "evidence/build-development-report.json").read_text()
                )
                self.assertEqual(failure_report["status"], "failed")
                self.assertEqual(failure_report["retainedPublishedApp"], str(final_app))
                self.assertIn(f"synthetic report {phase} failure", failure_report["error"])
                self.assertEqual(original_inputs, {path: _digest(path) for path in original_inputs})


class BuildLocalCompatibilityTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        value = os.environ.get("D_MB_TEST_TMP_ROOT")
        if not value:
            raise RuntimeError("D_MB_TEST_TMP_ROOT is required")
        cls.output_root = Path(value)

    def setUp(self) -> None:
        self.case = Path(tempfile.mkdtemp(prefix="d-mb-build-local-", dir=self.output_root))
        self.project = self.case / "project"
        (self.project / "scripts").mkdir(parents=True)
        shutil.copy2(BUILD_LOCAL, self.project / "scripts/build-local.sh")
        (self.project / "scripts/verify-mlx-vendor.py").write_text("synthetic fixture\n", encoding="utf-8")
        (self.project / "D.xcworkspace").mkdir()
        self.fake_bin = self.case / "bin"
        self.args_log = self.case / "xcode-args.txt"
        _write_executable(self.fake_bin / "python3", "#!/bin/bash\nexit 0\n")
        _write_executable(self.fake_bin / "xcodebuild", '#!/bin/bash\nprintf "%s\\n" "$@" > "$XCODE_ARGS_LOG"\nprintf "synthetic xcodebuild\\n"\n')

    def tearDown(self) -> None:
        shutil.rmtree(self.case)

    def invoke(self, arguments: list[str], development: Path) -> subprocess.CompletedProcess[str]:
        environment = os.environ.copy()
        environment.update({
            "PATH": f"{self.fake_bin}:/usr/bin:/bin",
            "D_DEVELOPMENT_ROOT": str(development),
            "XCODE_ARGS_LOG": str(self.args_log),
        })
        environment.pop("D_SIGNING_CONFIG", None)
        return subprocess.run(
            ["/bin/bash", str(self.project / "scripts/build-local.sh"), *arguments],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            check=False,
            env=environment,
        )

    def test_no_arguments_preserve_defaults_and_explicit_offline_passthrough(self) -> None:
        default_root = self.case / "default development"
        result = self.invoke([], default_root)
        self.assertEqual(result.returncode, 0, result.stderr)
        arguments = self.args_log.read_text().splitlines()
        self.assertIn(str(default_root / "DerivedData"), arguments)
        self.assertIn(str(default_root / "SourcePackages-App"), arguments)
        self.assertIn("-onlyUsePackageVersionsFromResolvedFile", arguments)
        self.assertNotIn("-disableAutomaticPackageResolution", arguments)
        self.assertNotIn("-skipPackageUpdates", arguments)

        explicit = self.case / "explicit paths"
        derived = explicit / "Derived Data"
        packages = explicit / "Source Packages"
        log = explicit / "logs/xcode.log"
        cache = explicit / "Package Cache"
        result = self.invoke([
            "--derived-data-path", str(derived),
            "--source-packages-path", str(packages),
            "--package-cache-path", str(cache),
            "--log-path", str(log),
            "--offline",
        ], self.case / "unused development")
        self.assertEqual(result.returncode, 0, result.stderr)
        arguments = self.args_log.read_text().splitlines()
        for expected in (
            str(derived), str(packages), "-packageCachePath", str(cache), "-disableAutomaticPackageResolution",
            "-skipPackageUpdates", "-onlyUsePackageVersionsFromResolvedFile",
        ):
            self.assertIn(expected, arguments)
        self.assertTrue(log.is_file())


class PreparedIdentityTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(dir=os.environ.get("D_MB_TEST_TMP_ROOT"))
        self.root = Path(self.temporary.name)
        self.core = _load_coordinator(TARGET, "d_prepared_identity")
        self.git("init", "-q")
        self.git("config", "user.name", "Fixture")
        self.git("config", "user.email", "fixture@example.invalid")
        (self.root / "D").mkdir(); (self.root / "docs").mkdir()
        (self.root / "D/Main.swift").write_text("let value = 1\n")
        self.git("add", "D/Main.swift"); self.git("commit", "-qm", "fixture product")
        self.production = self.git("rev-parse", "HEAD").strip()
        (self.root / "docs/receipt.md").write_text("fixture receipt\n")
        self.git("add", "docs/receipt.md"); self.git("commit", "-qm", "fixture docs")
        self.delivery = self.git("rev-parse", "HEAD").strip()

    def tearDown(self): self.temporary.cleanup()
    def git(self, *args):
        return subprocess.check_output(["git", "-C", str(self.root), *args], stderr=subprocess.DEVNULL).decode()

    def test_finder_metadata_only_after_publication_is_recorded_not_deleted(self):
        stage = self.root / ".d-candidate-fixture"
        stage.mkdir()
        info = stage / ".DS_Store"
        info.write_bytes(b"finder")
        with self.assertRaises(OSError):
            self.core._finish_app_stage(stage, {})
        report = {"finalApp": str(self.root / "D.app")}
        self.core._finish_app_stage(stage, report)
        self.assertEqual(report["retainedFinderMetadataStage"], str(stage))
        self.assertEqual(info.read_bytes(), b"finder")
        (stage / "unexpected").touch()
        with self.assertRaises(OSError):
            self.core._finish_app_stage(stage, report)
        (stage / "unexpected").unlink()
        info.unlink()
        info.symlink_to(self.root / "D/Main.swift")
        with self.assertRaises(OSError):
            self.core._finish_app_stage(stage, report)
        self.assertTrue(info.is_symlink())

    def test_clean_and_document_successor_identify_actual_product_bytes(self):
        value = self.core._prepared_source(self.root, self.production, self.delivery)
        self.assertEqual(value["production"], self.production)
        self.assertEqual(len(value["productSHA256"]), 64)
        (self.root / "docs/receipt.md").write_text("receipt draft\n")
        self.assertEqual(self.core._prepared_source(self.root, self.production, self.delivery), value)

    def test_dirty_staged_and_untracked_product_inputs_are_rejected(self):
        source = self.root / "D/Main.swift"
        source.write_text("let value = 2\n")
        with self.assertRaises(self.core.BuildError): self.core._prepared_source(self.root, self.production, self.delivery)
        self.git("add", "D/Main.swift")
        source.write_text("let value = 1\n")  # index still differs even if worktree returns to production
        with self.assertRaises(self.core.BuildError): self.core._prepared_source(self.root, self.production, self.delivery)
        self.git("add", "D/Main.swift")
        (self.root / "D/new.swift").write_text("let fresh = 1\n")
        with self.assertRaises(self.core.BuildError): self.core._prepared_source(self.root, self.production, self.delivery)

    def test_product_successor_and_nonancestor_cannot_be_labelled_document_delivery(self):
        (self.root / "D/Main.swift").write_text("let value = 3\n")
        self.git("add", "D/Main.swift"); self.git("commit", "-qm", "fixture product change")
        head = self.git("rev-parse", "HEAD").strip()
        with self.assertRaises(self.core.BuildError): self.core._prepared_source(self.root, self.production, head)
        with self.assertRaises(self.core.BuildError): self.core._prepared_source(self.root, head, self.delivery)

    def test_stale_info_marker_is_rejected_before_signing(self):
        import plistlib
        info = self.root / "D/Info.plist"
        info.write_bytes(plistlib.dumps({"DSourceCommit": "f" * 40}))
        with self.assertRaises(self.core.BuildError): self.core._prepared_info(info, self.production, self.delivery)
        info.write_bytes(plistlib.dumps({"NSMicrophoneUsageDescription": "fixture"}))
        result = self.core._prepared_info(info, self.production, self.delivery)
        self.assertEqual(result["DSourceCommit"], self.production)
        self.assertEqual(result["DDeliveryCommit"], self.delivery)

    def test_ordinary_candidate_rejects_test_bundle_and_detached_symbols_without_mutating_them(self):
        app = self.root / "candidate.app"
        plugins = app / "Contents/PlugIns"
        plugins.mkdir(parents=True)
        # A legitimate plugin is not a test merely because it uses PlugIns.
        (plugins / "Example.appex").mkdir()
        self.core._reject_test_artifacts(app)
        for name in ("DTests.xctest", "DTests.xctest.dSYM"):
            with self.subTest(name=name):
                artifact = plugins / name
                artifact.mkdir()
                (artifact / "fixture").write_bytes(b"preserve")
                with self.assertRaisesRegex(self.core.BuildError, "test artifact"):
                    self.core._reject_test_artifacts(app)
                self.assertEqual((artifact / "fixture").read_bytes(), b"preserve")
                (artifact / "fixture").unlink(); artifact.rmdir()
        link = plugins / "Other.XCTEST"
        link.symlink_to(self.root / "absent-test-target")
        with self.assertRaisesRegex(self.core.BuildError, "test artifact"):
            self.core._reject_test_artifacts(app)
        self.assertTrue(link.is_symlink())

    def test_unreadable_candidate_is_not_reported_as_test_free(self):
        from unittest.mock import patch
        def denied(path, **kwargs):
            kwargs["onerror"](PermissionError("fixture traversal denied"))
            return iter(())
        with patch.object(self.core.os, "walk", side_effect=denied):
            with self.assertRaisesRegex(self.core.BuildError, "cannot inspect ordinary candidate"):
                self.core._reject_test_artifacts(self.root / "candidate.app")


class PreparedChannelTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(dir=os.environ.get("D_MB_TEST_TMP_ROOT"))
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name).resolve()
        self.source = self.root / "source"
        self.build = _load_coordinator(TARGET, "d_channel_fixture")
        self.identity = self.source / "Release/Identity.xcconfig"
        self.identity.parent.mkdir(parents=True)
        self.identity.write_text("""// Local rehearsal
D_PRODUCT_FILE_NAME = Studio One
D_DISPLAY_NAME = 画室
D_RELEASE_BUNDLE_ID =
D_RELEASE_TEAM =
D_COPYRIGHT = © 2026 Studio
D_SUPPORT_EMAIL = team@example.invalid
D_SUPPORT_URL = https:/$()/example.invalid/contact
D_PRIVACY_URL = https://example.invalid/privacy // offline
D_USES_NON_EXEMPT_ENCRYPTION =
""")
        self.plist = self.source / "D/Info.plist"
        self.plist.parent.mkdir()
        self.plist.write_bytes(plistlib.dumps({
            "LSApplicationCategoryType": "public.app-category.graphics-design",
            "NSHumanReadableCopyright": "original", "Unknown": {"retain": True},
            "CFBundleDocumentTypes": [{"LSHandlerRank": "Owner", "CFBundleTypeRole": "Editor"}],
            "NSMicrophoneUsageDescription": "unchanged",
        }))
        self.cfg = {"channel": "store", "configuration": "Release", "bundleID": "invalid.example.rehearsal",
                    "signingTeam": "0123456789"}

    def test_identity_defaults_overrides_and_invalid_settings(self):
        settings = self.build._prepared_settings
        defaults = settings(self.source, {})
        self.assertEqual((defaults["D_PRODUCT_FILE_NAME"], defaults["D_DISPLAY_NAME"]), ("Studio One", "画室"))
        renamed = settings(self.source, {"productName": "New", "displayName": "新名称"})
        self.assertEqual((renamed["D_PRODUCT_FILE_NAME"], renamed["D_DISPLAY_NAME"]), ("New", "新名称"))
        for change in ({"channel": "other"}, {"configuration": "Debug"}, {"bundleID": "first-test.D"},
                       {"displayName": "Title\nOTHER = YES"}, {"displayName": "$(TARGET_NAME)"},
                       *({"productName": name} for name in ("..", "/tmp/X", "../X", "A.app", "A\nB", "A$()", "A//B"))):
            with self.subTest(change=change), self.assertRaises(self.build.BuildError):
                settings(self.source, {**self.cfg, **change})
        for content in ("D_RELEASE_BUNDLE_ID = invalid.example.other", "D_RELEASE_TEAM = ABCDE12345",
                        "D_DISPLAY_NAME = One\nD_DISPLAY_NAME = Two", "D_PRODUCT_FILE_NAME = $(TARGET_NAME)"):
            self.identity.write_text(content)
            with self.subTest(content=content), self.assertRaises(self.build.BuildError):
                settings(self.source, self.cfg)
        self.identity.unlink()
        with self.assertRaises(self.build.BuildError):
            settings(self.source, self.cfg)
        self.assertEqual(settings(self.source, {}), {"D_PRODUCT_FILE_NAME": "D", "D_DISPLAY_NAME": "D"})

    def test_real_identity_is_resolved_before_build_and_nested_types_checked(self):
        root = TARGET.parents[1]
        for channel in ("preview", "store"):
            cfg = {**self.cfg, "channel": channel}
            settings = self.build._prepared_settings(root, cfg)
            cfg["productName"] = settings["D_PRODUCT_FILE_NAME"]
            from unittest.mock import patch
            with patch.object(self.build.subprocess, "check_output", return_value="1780000000"):
                expected = self.build._prepared_info(root / "D/Info.plist", SOURCE_HEAD, PIN_REVISION,
                                                     channel=channel, settings=settings)
            actual = {**expected, "CFBundleIdentifier": cfg["bundleID"], "CFBundleExecutable": cfg["productName"]}
            self.assertNotIn(b"$(D_", plistlib.dumps(actual))
            self.assertEqual(actual["CFBundleDocumentTypes"][0]["LSItemContentTypes"], [settings["D_DPROJECT_TYPE"]])
            self.build._verify_built_info(actual, expected, cfg)
            with self.assertRaisesRegex(self.build.BuildError, "UTExportedTypeDeclarations"):
                self.build._verify_built_info({**actual, "UTExportedTypeDeclarations": []}, expected, cfg)
        with self.assertRaises(self.build.BuildError):
            self.build._expand_identity({"s": ["$(D_UNREVIEWED)"]}, {})

    def test_store_plist_and_preview_have_separate_identity_rules(self):
        from datetime import datetime, timedelta, timezone
        stamp = datetime(2026, 12, 25, 14, 29, tzinfo=timezone(timedelta(hours=9)))
        settings = self.build._prepared_settings(self.source, self.cfg)
        original = plistlib.loads(self.plist.read_bytes())
        original.update(DSourceCommit=SOURCE_HEAD, DDeliveryCommit=PIN_REVISION, DDeliveryChannel="local-preview",
                        DProductInputSHA256="old", DResourceManifestSHA256="old", DBuildConfiguration="Debug")
        self.plist.write_bytes(plistlib.dumps(original))
        args = (self.plist, SOURCE_HEAD, PIN_REVISION)
        with mock.patch.object(subprocess, "check_output", return_value=str(int(stamp.timestamp()))):
            preview = self.build._prepared_info(*args, settings=settings)
            self.assertEqual(preview["CFBundleVersion"], "2026.12.25-1429")
            self.assertEqual(preview["CFBundleDocumentTypes"][0]["LSHandlerRank"], "None")
            self.assertEqual(preview["DDeliveryChannel"], "local-preview")
            self.assertEqual(preview["CFBundleDisplayName"], "画室")
            store = self.build._prepared_info(*args, channel="store", settings=settings)
            self.assertEqual(store["DBuildLabel"], preview["CFBundleVersion"])
            self.assertEqual(store["CFBundleVersion"], "2026.1225.1429")
            self.assertEqual(store["CFBundleDocumentTypes"], original["CFBundleDocumentTypes"])
            self.assertFalse(set(self.build.PREVIEW_MARKERS).intersection(store))
            self.assertEqual(store["NSHumanReadableCopyright"], "© 2026 Studio")
            self.assertEqual(store["DSupportEmail"], "team@example.invalid")
            self.assertEqual(store["DSupportURL"], "https://example.invalid/contact")
            self.assertEqual(store["DPrivacyURL"], "https://example.invalid/privacy")
            self.assertEqual(store["NSMicrophoneUsageDescription"], "unchanged")
            self.assertEqual(store["Unknown"], {"retain": True})
            self.assertNotIn("ITSAppUsesNonExemptEncryption", store)
            for setting, expected in [("YES", True), ("NO", False)]:
                settings["D_USES_NON_EXEMPT_ENCRYPTION"] = setting
                result = self.build._prepared_info(*args, channel="store", settings=settings)
                self.assertIs(result["ITSAppUsesNonExemptEncryption"], expected)
            settings["D_USES_NON_EXEMPT_ENCRYPTION"] = "unset"
            with self.assertRaises(self.build.BuildError):
                self.build._prepared_info(*args, channel="store", settings=settings)
            with self.assertRaisesRegex(self.build.BuildError, "stale source"):
                self.build._prepared_info(self.plist, PIN_REVISION, SOURCE_HEAD, channel="store")

    def test_built_identity_rejects_preview_leaks_wrong_name_rank_or_encryption_type(self):
        cfg = {**self.cfg, "productName": "Studio One"}
        settings = self.build._prepared_settings(self.source, cfg)
        settings["D_USES_NON_EXEMPT_ENCRYPTION"] = "NO"
        with mock.patch.object(subprocess, "check_output", return_value="1798156800"):
            expected = self.build._prepared_info(self.plist, SOURCE_HEAD, PIN_REVISION, channel="store", settings=settings)
        actual = {**expected, "CFBundleExecutable": cfg["productName"], "CFBundleIdentifier": cfg["bundleID"]}
        self.build._verify_built_info(actual, expected, cfg)
        for change in ({"CFBundleExecutable": "D"}, {"CFBundleDisplayName": "D"}, {"CFBundleIdentifier": "wrong"},
                       {"CFBundleDocumentTypes": [{"LSHandlerRank": "None"}]}, {"ITSAppUsesNonExemptEncryption": 0},
                       *({key: "stale"} for key in self.build.PREVIEW_MARKERS)):
            with self.subTest(change=change), self.assertRaises(self.build.BuildError):
                self.build._verify_built_info({**actual, **change}, expected, cfg)

    def exercise_archive(self, *, corrupt_copy=False, corrupt_catalog=False):
        """Drive the actual prepared coordinator, with synthetic resource, Xcode and signing boundaries."""
        run = self.root / "run"
        archive = self.root / "test.xcarchive"
        output = self.root / "Studio One.app"
        config = self.root / "config.json"
        cfg = {**self.cfg, "sourceRoot": str(self.source), "productionCommit": SOURCE_HEAD,
               "deliveryCommit": PIN_REVISION, "archivePath": str(archive), "outputApp": str(output)}
        for field in ("preparedResources", "sourcePackages", "packageCache", "signingConfig"):
            path = self.root / field
            if field == "signingConfig":
                path.write_text("D_DEVELOPMENT_SIGNING_IDENTITY = fixture")
            else:
                path.mkdir()
            cfg[field] = str(path)
        config.write_text(json.dumps(cfg))
        core = mock.Mock()
        core.ReleaseArchitectures.return_value.universal = []
        core.ReleaseArchitectures.return_value.arm64 = {Path("Contents/MacOS/Studio One")}
        core.ENGINE_CONTRACTS = {"fixture": {"required": []}}
        core.trial_processes.return_value = {}
        core.shipping_processes.return_value = {}
        core.validate_prepared.return_value = {"engines": {"fixture": {"files": []}}}
        core.inspect_engine.return_value = {"files": []}
        core.check_zero_weights.return_value = {}
        core.space_identity.return_value = ("fixture", 100_000_000_000)
        core.tree_size.return_value = {"bytes": 10, "entries": 2}
        core.require_space.return_value = []
        core._publish_exclusive.side_effect = lambda src, dst: src.rename(dst)
        source = {"production": SOURCE_HEAD, "delivery": PIN_REVISION, "productSHA256": "digest"}

        def xcode(name, command, environment, log, timeout, stages):
            self.assertEqual(command[-3:], ["-archivePath", str(archive), "archive"])
            self.assertIn("ARCHS=arm64", command)
            self.assertIn("-skipPackageUpdates", command)
            self.assertNotIn("-allowProvisioningUpdates", command)
            self.assertEqual(environment["GIT_ALLOW_PROTOCOL"], "file")
            info = plistlib.loads((run / "Candidate-Info.plist").read_bytes())
            settings = (run / "Candidate.xcconfig").read_text()
            self.assertIn("D_PRODUCT_FILE_NAME = Studio One\n", settings)
            self.assertIn("CURRENT_PROJECT_VERSION = " + info["CFBundleVersion"] + "\n", settings)
            self.assertIn("CODE_SIGN_STYLE = Manual", settings)
            info.update(CFBundleIdentifier=cfg["bundleID"], CFBundleExecutable="Studio One")
            contents = archive / "Products/Applications" / output.name / "Contents"
            (contents / "Resources/Engines/fixture").mkdir(parents=True)
            for path in ("Backends/MLX/Sources/DMLXBackend/Resources/engine-catalog.json",
                         "Packages/UI/Sources/DWorkbench/Models/Resources/declared-engine-index.json"):
                index = self.source / path
                index.parent.mkdir(exist_ok=True, parents=True)
                index.write_text(json.dumps({"test": index.name}))
                shutil.copyfile(index, contents / "Resources" / index.name)
            (contents / "MacOS").mkdir()
            (contents / "MacOS/Studio One").write_bytes(b"fixture")
            (contents / "Info.plist").write_bytes(plistlib.dumps(info))

        def copy_app(module, built, target, *args):
            shutil.copytree(built, target)
            if corrupt_catalog:
                (target / "Contents/Resources/declared-engine-index.json").write_text("{}")
            if corrupt_copy:
                (target / "Contents/MacOS/Studio One").write_bytes(b"different")
            return {}

        outputs = ["1798156800", b"Authority=Apple Development: fixture\nTeamIdentifier=0123456789\n",
                   plistlib.dumps({"com.apple.security.app-sandbox": True})]
        with mock.patch.multiple(self.build, __file__=str(self.source / "scripts/build-development-app.py"),
                                 _prepared_source=mock.Mock(return_value=source), _run_stage=xcode,
                                 _copy_prepared_app=copy_app), \
                mock.patch.multiple(importlib.util, spec_from_file_location=mock.Mock(),
                                    module_from_spec=mock.Mock(return_value=core)), \
                mock.patch.multiple(subprocess, check_output=mock.Mock(side_effect=outputs), run=mock.Mock()):
            return self.build._execute_prepared(config, run, 10)

    def test_store_archive_uses_external_provenance_and_renamed_executable(self):
        report, path = self.exercise_archive()
        self.assertEqual(json.loads(path.read_text()), report)
        self.assertEqual(report["channel"], "store")
        self.assertEqual(report["production"], SOURCE_HEAD)
        self.assertEqual(report["executableSHA256"], hashlib.sha256(b"fixture").hexdigest())
        self.assertEqual(len(report["resourceManifestSHA256"]), 64)
        self.assertRegex(report["bundleVersion"], r"^\d{4}\.\d{4}\.\d{4}$")
        info = plistlib.loads((Path(report["finalApp"]) / "Contents/Info.plist").read_bytes())
        self.assertFalse(set(self.build.PREVIEW_MARKERS).intersection(info))

    def test_catalog_mismatch_never_publishes(self):
        with self.assertRaisesRegex(self.build.BuildError, "extension catalog differs"):
            self.exercise_archive(corrupt_catalog=True)
        self.assertFalse((self.root / "Studio One.app").exists())

    def test_copy_mismatch_leaves_failed_receipt_and_archive_without_publication(self):
        with self.assertRaisesRegex(self.build.BuildError, "copied candidate identity"):
            self.exercise_archive(corrupt_copy=True)
        self.assertFalse((self.root / "Studio One.app").exists())
        self.assertTrue((self.root / "test.xcarchive").exists())
        self.assertEqual(json.loads((self.root / "run/build-report.json").read_text())["status"], "failed")


class BuildCacheAndRetentionTests(unittest.TestCase):
    def setUp(self):
        self.core = _load_coordinator(TARGET, "d_cache_retention_fixture")
        self.temporary = tempfile.TemporaryDirectory(); self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name).resolve()
        self.source = self.root / "source"; self.source.mkdir()
        self.cfg = {"buildCacheRoot": str(self.root / "caches"), "configuration": "Release", "bundleID": "D.fixture", "signingTeam": "1234567890"}

    def outputs(self, argv, **kw):
        if argv[0] == "git": return str(self.source / ".git").encode()
        return b"fixed-toolchain"

    def test_cache_lease_and_configuration_are_isolated(self):
        with mock.patch.object(self.core.subprocess, "check_output", side_effect=self.outputs):
            path, lease, report = self.core._ordinary_cache(self.source, self.cfg, self.root / "run1")
            try:
                with self.assertRaises(BlockingIOError): self.core._ordinary_cache(self.source, self.cfg, self.root / "run2")
                changed = {**self.cfg, "configuration": "Debug"}
                other, other_lease, _ = self.core._ordinary_cache(self.source, changed, self.root / "run3")
                other_lease.close(); self.assertNotEqual(path, other)
                for change in ({"channel": "store"}, {"productName": "Studio One"}):
                    other, other_lease, _ = self.core._ordinary_cache(self.source, {**self.cfg, **change}, self.root / "run3")
                    other_lease.close()
                    self.assertNotEqual(path, other)
            finally: lease.close()
            same, again, _ = self.core._ordinary_cache(self.source, self.cfg, self.root / "run4")
            again.close(); self.assertEqual(path, same)
            test = path / "Build/Products/Release/D.app/Contents/PlugIns/DTests.xctest"; test.mkdir(parents=True)
            with self.assertRaisesRegex(self.core.BuildError, "test artifact"):
                self.core._ordinary_cache(self.source, self.cfg, self.root / "run5")

    def test_publication_clone_and_fallback_share_bounded_stage_and_drain(self):
        import sys
        resource = _load_coordinator(TARGET.with_name("prepare-development-resources.py"), "d_copy_timeout_fixture")
        source = self.root / "copy-source"; source.mkdir(); (source / "data").write_bytes(b"original")
        original = self.core._run_stage
        for fallback in [False, True]:
            run_root = self.root / ("fallback" if fallback else "clone"); run_root.mkdir()
            stages = []; target = run_root / "D.app"
            def stage(name, argv, env, log, timeout, records):
                code = "raise SystemExit(1)" if fallback and name.endswith("clone") else "import time; time.sleep(30)"
                return original(name, [sys.executable, "-c", code], env, log, timeout, records)
            with mock.patch.object(resource, "require_space", return_value=[]), mock.patch.object(self.core, "_run_stage", side_effect=stage):
                with self.assertRaises(self.core.StageError):
                    self.core._copy_prepared_app(resource, source, target, run_root, 0.25, stages)
            self.assertEqual(len(stages), 2 if fallback else 1)
            self.assertEqual(stages[-1]["status"], "timed-out")
            self.assertFalse(stages[-1]["cleanupIncomplete"])
            self.assertIn("durationSeconds", stages[-1]); self.assertFalse(target.exists())
            self.assertEqual((source / "data").read_bytes(), b"original")

    def make_app(self, name, product=None):
        executable = product or "D"
        app = self.root / "CurrentD" / name / (executable + ".app")
        (app / "Contents/MacOS").mkdir(parents=True)
        binary = app / "Contents/MacOS" / executable
        binary.write_bytes(name.encode())
        info = {"DSourceCommit": name, "DResourceManifestSHA256": "resource"}
        report = self.root / (name + "-report.json")
        data = {"mode": "prepared-resources", "status": "packaged", "production": name,
                "resourceManifestSHA256": "resource", "finalApp": str(app), "executableSHA256": self.core._sha256(binary)}
        if product:
            info.update(CFBundleExecutable=product, CFBundleDisplayName="试用", CFBundleIdentifier="example.preview",
                        DDeliveryChannel="local-preview", DDeliveryCommit=name, DProductInputSHA256="input",
                        DBuildConfiguration="Release", DBuildLabel="2026.12.25-1429", CFBundleVersion="2026.12.25-1429")
            data.update(channel="preview", productName=product, displayName="试用", bundleID="example.preview",
                        delivery=name, productSHA256="input", configuration="Release",
                        buildLabel=info["DBuildLabel"], bundleVersion=info["CFBundleVersion"])
        (app / "Contents/Info.plist").write_bytes(plistlib.dumps(info))
        report.write_text(json.dumps(data))
        return app, report, {"report": str(report), "production": name, "executableSHA256": data["executableSHA256"]}

    def test_only_preview_can_register_and_renamed_binary_remains_bound_to_receipt(self):
        app, report, _ = self.make_app("renamed", "Studio One")
        receipt = self.root / "CurrentD/retention.json"
        preview = json.loads(report.read_text())
        with mock.patch.object(self.core.subprocess, "run") as command:
            report.write_text(json.dumps({**preview, "channel": "store"}))
            with self.assertRaisesRegex(self.core.BuildError, "preview"):
                self.core.accept_generated_candidate(report, receipt)
            command.assert_not_called()
            self.assertFalse(receipt.exists())
            report.write_text(json.dumps(preview))
            self.core.accept_generated_candidate(report, receipt)
            before = receipt.read_bytes()
            record = json.loads(before)["owned"][str(app)]
            self.core._validate_retained_app(app, record)
            for change in ({"channel": "store"}, {"productName": "../Other"}, {"productName": "D"}):
                report.write_text(json.dumps({**preview, **change}))
                with self.assertRaises(self.core.BuildError):
                    self.core._validate_retained_app(app, record)
            report.write_text(json.dumps(preview))
            (app / "Contents/MacOS/D").write_bytes(b"renamed")
            (app / "Contents/MacOS/Studio One").write_bytes(b"modified")
            with self.assertRaises(self.core.BuildError):
                self.core.accept_generated_candidate(report, receipt)
            self.assertEqual(receipt.read_bytes(), before)
            self.assertTrue(app.exists())

    def test_acceptance_only_retires_owned_superseded_apps_not_unknown_or_counterexamples(self):
        old, _, old_record = self.make_app("old")
        fallback, _, fallback_record = self.make_app("prior-fallback")
        named, _, named_record = self.make_app("named")
        unknown, _, _ = self.make_app("manual")
        new, report, _ = self.make_app("new")
        receipt = self.root / "CurrentD/retention.json"
        receipt.write_text(json.dumps({"version": 1, "current": str(old), "fallback": str(fallback), "protected": [str(named)],
            "owned": {str(old): old_record, str(fallback): fallback_record, str(named): named_record}}))
        def command(argv, **kw): return subprocess.CompletedProcess(argv, 1 if "lsof" in argv[0] else 0, b"", b"")
        with mock.patch.object(self.core.subprocess, "run", side_effect=command):
            result = self.core.accept_generated_candidate(report, receipt)
        self.assertEqual(result["deleted"], [str(fallback)])
        self.assertTrue(all(p.exists() for p in [old, named, unknown, new]))
        self.assertEqual(json.loads(receipt.read_text())["fallback"], str(old))
        with mock.patch.object(self.core.subprocess, "run", side_effect=command):
            repeated = self.core.accept_generated_candidate(report, receipt)
        self.assertEqual(repeated["fallback"], str(old))
        self.assertEqual(repeated["deleted"], [])
        self.assertTrue(old.exists())

    def test_unavailable_current_preserves_valid_fallback_on_acceptance_and_repeat(self):
        for damage in ["missing", "executable", "source", "resource"]:
            with self.subTest(damage=damage):
                old, _, old_record = self.make_app("old-" + damage)
                fallback, _, fallback_record = self.make_app("fallback-" + damage)
                new, report, _ = self.make_app("new-" + damage)
                receipt = self.root / "CurrentD/retention.json"
                receipt.write_text(json.dumps({"version": 1, "current": str(old), "fallback": str(fallback),
                    "protected": [], "owned": {str(old): old_record, str(fallback): fallback_record}}))
                if damage == "missing": shutil.rmtree(old)
                elif damage == "executable": (old / "Contents/MacOS/D").write_bytes(b"changed")
                else:
                    import plistlib
                    info_path = old / "Contents/Info.plist"
                    info = plistlib.loads(info_path.read_bytes())
                    info["DSourceCommit" if damage == "source" else "DResourceManifestSHA256"] = "changed"
                    info_path.write_bytes(plistlib.dumps(info))
                def command(argv, **kw): return subprocess.CompletedProcess(argv, 1 if "lsof" in argv[0] else 0, b"", b"")
                with mock.patch.object(self.core.subprocess, "run", side_effect=command):
                    result = self.core.accept_generated_candidate(report, receipt)
                    self.assertTrue(fallback.exists(), "the usable rollback must not be retired")
                    self.assertEqual(result["fallback"], str(fallback))
                    self.assertEqual(result["deleted"], [])
                    repeated = self.core.accept_generated_candidate(report, receipt)
                self.assertTrue(fallback.exists())
                self.assertEqual(repeated["fallback"], str(fallback))
                self.assertEqual(json.loads(receipt.read_text())["current"], str(new))
                if damage != "missing": self.assertTrue(old.exists(), "changed objects stay untouched")

    def test_manual_fallback_is_validated_but_never_becomes_tool_owned(self):
        old, _, old_record = self.make_app("missing-current")
        fallback, _, _ = self.make_app("manual-fallback")
        new, report, _ = self.make_app("candidate")
        receipt = self.root / "CurrentD/retention.json"
        receipt.write_text(json.dumps({"version": 1, "current": str(old), "fallback": str(fallback),
            "protected": [], "owned": {str(old): old_record}}))
        shutil.rmtree(old)
        def command(argv, **kw): return subprocess.CompletedProcess(argv, 1 if "lsof" in argv[0] else 0, b"", b"")
        with mock.patch.object(self.core.subprocess, "run", side_effect=command):
            result = self.core.accept_generated_candidate(report, receipt)
        self.assertEqual(result["fallback"], str(fallback))
        self.assertTrue(new.exists() and fallback.exists())
        self.assertNotIn(str(fallback), json.loads(receipt.read_text())["owned"])

    def test_invalid_signature_keeps_existing_fallback(self):
        old, _, old_record = self.make_app("invalid-signature")
        fallback, _, fallback_record = self.make_app("signed-rollback")
        new, report, _ = self.make_app("new-signed")
        receipt = self.root / "CurrentD/retention.json"
        receipt.write_text(json.dumps({"version": 1, "current": str(old), "fallback": str(fallback),
            "protected": [], "owned": {str(old): old_record, str(fallback): fallback_record}}))
        def command(argv, **kw):
            if argv[0] == "codesign" and argv[-1] == str(old):
                raise subprocess.CalledProcessError(1, argv)
            return subprocess.CompletedProcess(argv, 1 if "lsof" in argv[0] else 0, b"", b"")
        with mock.patch.object(self.core.subprocess, "run", side_effect=command):
            result = self.core.accept_generated_candidate(report, receipt)
        self.assertEqual(result["fallback"], str(fallback))
        self.assertTrue(result["retirementPaused"])
        self.assertTrue(old.exists() and fallback.exists() and new.exists())
        self.assertEqual(result["deleted"], [])

    def test_no_verified_rollback_pauses_retirement_but_accepts_candidate(self):
        old, _, old_record = self.make_app("missing-both-current")
        fallback, _, fallback_record = self.make_app("missing-both-fallback")
        earlier, _, earlier_record = self.make_app("another-owned")
        new, report, _ = self.make_app("new-without-rollback")
        receipt = self.root / "CurrentD/retention.json"
        receipt.write_text(json.dumps({"version": 1, "current": str(old), "fallback": str(fallback),
            "protected": [], "owned": {str(old): old_record, str(fallback): fallback_record, str(earlier): earlier_record}}))
        shutil.rmtree(old); shutil.rmtree(fallback)
        def command(argv, **kw): return subprocess.CompletedProcess(argv, 1 if "lsof" in argv[0] else 0, b"", b"")
        with mock.patch.object(self.core.subprocess, "run", side_effect=command):
            for _ in range(2):
                result = self.core.accept_generated_candidate(report, receipt)
                self.assertIsNone(result["fallback"])
                self.assertEqual(result["current"], str(new))
                self.assertEqual(result["deleted"], [])
                self.assertTrue(result["retirementPaused"])
                self.assertTrue(earlier.exists())

    def test_failed_candidate_and_busy_old_app_cannot_destroy_current(self):
        old, _, old_record = self.make_app("old")
        earlier, _, earlier_record = self.make_app("earlier")
        new, report, _ = self.make_app("new")
        receipt = self.root / "CurrentD/retention.json"
        initial = {"version": 1, "current": str(old), "fallback": str(earlier), "protected": [], "owned": {str(old): old_record, str(earlier): earlier_record}}
        receipt.write_text(json.dumps(initial)); before = receipt.read_bytes()
        original = json.loads(report.read_text()); report.write_text(json.dumps({**original, "status": "failed"}))
        with self.assertRaises(self.core.BuildError): self.core.accept_generated_candidate(report, receipt)
        self.assertEqual(receipt.read_bytes(), before); self.assertTrue(old.exists())
        report.write_text(json.dumps(original))
        with mock.patch.object(self.core.subprocess, "run", return_value=subprocess.CompletedProcess([], 0, b"123", b"")):
            result = self.core.accept_generated_candidate(report, receipt)
        self.assertEqual(result["deleted"], []); self.assertEqual(len(result["skipped"]), 1)
        self.assertTrue(old.exists() and earlier.exists())


if __name__ == "__main__":
    unittest.main()
