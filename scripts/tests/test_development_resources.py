from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path
import plistlib
import shutil
import stat
import struct
import subprocess
import sys
import tempfile
import unittest


REPOSITORY = Path(__file__).resolve().parents[2]
PREPARE = REPOSITORY / "scripts/prepare-development-resources.py"
EMBED = REPOSITORY / "scripts/embed-development-resources.py"
ENGINE_NAMES = (
    "AudioEngine.dengine",
    "MRT2MusicEngine.dengine",
    "VideoEngine.dengine",
    "PitchEngine.dengine",
)
CONTRACTS = {
    "AudioEngine.dengine": (
        "d-audio-engine", "provider/d_audio_backend.py", "vendor",
        ("python/bin/python3", "provider/d_audio_backend.py", "provider/d_audio_access.py",
         "provider/d_audio_contract.py", "model-manifests/sm-music.json", "model-manifests/sm-sfx.json",
         "model-manifests/medium.json", "provider/d_audio_sa3.py"),
    ),
    "MRT2MusicEngine.dengine": (
        "d-mrt2-music-engine", "provider/d_audio_mrt2_backend.py", "vendor",
        ("python/bin/python3", "provider/d_audio_mrt2_backend.py", "provider/d_audio_access.py",
         "provider/d_audio_contract.py", "model-manifests/mrt2-small.json",
         "provider/d_audio_mrt2_contract.py", "provider/d_mrt2_export.py"),
    ),
    "VideoEngine.dengine": (
        "d-video-engine", "provider/d_video_run.py", "Vendor",
        ("python/bin/python3", "provider/d_video_run.py", "provider/d_video_model.py",
         "provider/d_video_prepare.py", "provider/d_audio_access.py", "model-manifests/wan21.json",
         "Vendor/wan21/__init__.py", "Vendor/wan21/PROVENANCE.json",
         "Vendor/wan21/LICENSE-MIT.txt", "Vendor/wan21/LICENSE-WAN-APACHE-2.0.txt"),
    ),
    "PitchEngine.dengine": (
        "d-pitch-engine", "provider/d_pitch_analysis_backend.py",
        "python/lib/python3.12/site-packages/swift_f0",
        ("python/bin/python3", "provider/d_pitch_analysis_backend.py", "provider/d_audio_access.py",
         "model-manifests/swift-f0.json", "python/lib/python3.12/site-packages/swift_f0/core.py"),
    ),
}

EXTERNAL_FILES = (
    "provider/d_ltx_gemma3.py", "provider/Patches/ltx23-gemma3-streaming.json",
    "provider/Patches/ltx25-gemma4-streaming.json", "provider/Patches/ltx-reject-token-truncation.json",
    "provider/Patches/ltx-raw.json", "provider/Patches/h3-raw.json",
    "provider/Patches/LTX-MIT-LICENSE.txt", "Licenses/h3-MIT.txt", "Licenses/h3-THIRD_PARTY_NOTICES.md",
)
CONTRACTS["ExternalVideoEngine.dengine"] = (
    "d-external-video-engine", "provider/app_video_driver.py", "native",
    ("python/bin/python3", "provider/app_video_driver.py", "provider/d_audio_access.py",
     "model-manifests/h3-fl2va-bf16.json", "native/h3", "native/h3_shaders.metal",
     "provider/Resources/h3-fl2va-bf16.json",
     "provider/Resources/ltx23-bf16.json", "provider/Resources/ltx23-q8-test.json", "provider/Resources/ltx25-bf16.json", "model-manifests/ltx25-bf16.json",
     *EXTERNAL_FILES),
)

CONTRACTS["ACEMusicEngine.dengine"] = (
    "d-ace-music-engine", "provider/d_audio_ace_backend.py", "vendor",
    ("python/bin/python3", "provider/d_audio_ace_backend.py", "provider/d_audio_access.py",
     "provider/d_audio_ace_contract.py", "provider/d_audio_contract.py", "provider/d_audio_mrt2_contract.py",
     "provider/d_ace_offline_runtime.py", "provider/d_ace_prepare.py", "provider/d_ace_ssd.py",
     "model-manifests/ace-xl-sft.json", "vendor/acestep/handler.py", "vendor/LICENSE"),
)


def digest(path: Path) -> str:
    value = hashlib.sha256()
    with path.open("rb") as handle:
        for block in iter(lambda: handle.read(1024 * 1024), b""):
            value.update(block)
    return value.hexdigest()


def manifest_files(root: Path) -> list[dict[str, object]]:
    result: list[dict[str, object]] = []
    for current, directories, files in os.walk(root, followlinks=False):
        current_path = Path(current)
        directories[:] = [name for name in directories if not (current_path / name).is_symlink()]
        for name in files:
            path = current_path / name
            relative = path.relative_to(root).as_posix()
            if relative == "engine.json" or path.is_symlink():
                continue
            info = path.stat()
            result.append({
                "path": relative,
                "sizeBytes": info.st_size,
                "sha256": digest(path),
                "executable": bool(info.st_mode & 0o111),
            })
    return sorted(result, key=lambda item: str(item["path"]))


def rewrite_engine_manifest(root: Path, name: str) -> None:
    kind, provider, vendor, _required = CONTRACTS[name]
    manifest = {
        "schemaVersion": 1,
        "kind": kind,
        "pythonABI": "3.12",
        "pythonExecutable": "python/bin/python3",
        "providerScript": provider,
        "vendorDirectory": vendor,
        "modelManifestsDirectory": "model-manifests",
        "files": manifest_files(root),
    }
    (root / "engine.json").write_text(
        json.dumps(manifest, ensure_ascii=False, sort_keys=True, indent=2) + "\n",
        encoding="utf-8",
    )


def write_engine(parent: Path, name: str) -> Path:
    root = parent / name
    kind, provider, vendor, required = CONTRACTS[name]
    del kind, provider
    for relative in required:
        path = root / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes((name + ":" + relative + "\n").encode("utf-8"))
    (root / vendor).mkdir(parents=True, exist_ok=True)
    (root / "python/bin/python3").chmod(0o755)
    if name == "ExternalVideoEngine.dengine":
        licenses = root / "Licenses/native"
        licenses.mkdir(parents=True)
        (licenses / "SOURCES.json").write_text("[]")
        for relative in EXTERNAL_FILES:
            if relative.startswith("Licenses/"):
                (root / relative).write_bytes((REPOSITORY / "Backends/Video/Packaging" / relative).read_bytes())
        (root / "runtime-origin.json").write_text(json.dumps({"nativeLibraries": []}))
    rewrite_engine_manifest(root, name)
    return root


def tree_snapshot(root: Path) -> dict[str, tuple[int, int, str]]:
    result: dict[str, tuple[int, int, str]] = {}
    for current, directories, files in os.walk(root, followlinks=False):
        current_path = Path(current)
        for name in directories + files:
            path = current_path / name
            relative = path.relative_to(root).as_posix()
            info = path.lstat()
            marker = os.readlink(path) if stat.S_ISLNK(info.st_mode) else ""
            result[relative] = (info.st_mode, info.st_mtime_ns, marker)
    return result


class DevelopmentResourceTests(unittest.TestCase):
    def setUp(self) -> None:
        self.root = Path(tempfile.mkdtemp(prefix="d development resources ü "))
        self.addCleanup(lambda: shutil.rmtree(self.root, ignore_errors=True))
        self.inputs = self.root / "prepared engine inputs"
        self.inputs.mkdir()
        self.engines = {name: write_engine(self.inputs, name) for name in ENGINE_NAMES}
        self.config = self.root / "local engines 配置.json"
        self.write_config()

    def write_config(self, engines: dict[str, str] | None = None) -> None:
        values = engines or {name: str(self.engines[name]) for name in ENGINE_NAMES}
        self.config.write_text(
            json.dumps({"schemaVersion": 1, "engines": values}, ensure_ascii=False, indent=2) + "\n",
            encoding="utf-8",
        )

    def run_cli(self, script: Path, *arguments: object) -> subprocess.CompletedProcess[str]:
        environment = os.environ.copy()
        environment["PYTHONDONTWRITEBYTECODE"] = "1"
        environment["TMPDIR"] = os.environ["TMPDIR"]
        return subprocess.run(
            [sys.executable, str(script), *(str(item) for item in arguments)],
            cwd=REPOSITORY,
            env=environment,
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            check=False,
        )

    def run_cli_with_read_only_stream(
        self,
        script: Path,
        arguments: list[object],
        *,
        stream: str,
        close_stdout: bool = False,
    ) -> subprocess.CompletedProcess[str]:
        descriptor_path = self.root / f"task owned read-only {stream} {len(list(self.root.iterdir()))}.txt"
        descriptor_path.write_text("task-owned descriptor fixture\n", encoding="utf-8")
        environment = os.environ.copy()
        environment["PYTHONDONTWRITEBYTECODE"] = "1"
        environment["TMPDIR"] = os.environ["TMPDIR"]

        def close_child_stdout() -> None:
            os.close(1)

        with descriptor_path.open("rb") as read_only:
            options: dict[str, object] = {
                "cwd": REPOSITORY,
                "env": environment,
                "text": True,
                "check": False,
                "timeout": 15,
                "stdout": read_only if stream == "stdout" else subprocess.PIPE,
                "stderr": read_only if stream == "stderr" else subprocess.PIPE,
            }
            if close_stdout:
                options["preexec_fn"] = close_child_stdout
            return subprocess.run(
                [sys.executable, str(script), *(str(item) for item in arguments)],
                **options,
            )

    def prepare(self, output: Path | None = None) -> tuple[Path, subprocess.CompletedProcess[str]]:
        target = output or self.root / "resource set 输出"
        result = self.run_cli(PREPARE, "--config", self.config, "--output", target)
        return target, result

    def assert_failure(self, result: subprocess.CompletedProcess[str]) -> dict[str, object]:
        self.assertEqual(result.returncode, 2, (result.stdout, result.stderr))
        self.assertTrue(result.stderr)
        self.assertNotIn('"status": "prepared"', result.stdout)
        try:
            report = json.loads(result.stderr.splitlines()[-1])
        except json.JSONDecodeError:
            self.fail(f"last stderr line was not diagnostic JSON: {result.stderr}")
        self.assertEqual(report["status"], "failed")
        return report

    def test_prepare_four_engines_and_reuse_without_modification(self) -> None:
        inputs_before = tree_snapshot(self.inputs)
        output, first = self.prepare()
        self.assertEqual(first.returncode, 0, first.stderr)
        self.assertEqual(json.loads(first.stdout)["status"], "prepared")
        self.assertEqual({item.name for item in (output / "Engines").iterdir()}, set(ENGINE_NAMES))
        manifest = json.loads((output / "development-resources.json").read_text(encoding="utf-8"))
        self.assertEqual(manifest["schemaVersion"], 1)
        self.assertEqual(set(manifest["engines"]), set(ENGINE_NAMES))
        self.assertEqual(tree_snapshot(self.inputs), inputs_before)
        before = tree_snapshot(output)

        _same, second = self.prepare(output)
        self.assertEqual(second.returncode, 0, second.stderr)
        self.assertEqual(json.loads(second.stdout)["status"], "reused")
        self.assertEqual(tree_snapshot(output), before)

    def test_optional_ace_requires_its_real_import_closure(self) -> None:
        name = "ACEMusicEngine.dengine"
        engine = write_engine(self.inputs, name)
        values = {key: str(value) for key, value in self.engines.items()}
        values[name] = str(engine)
        self.write_config(values)
        _prepared, result = self.prepare()
        self.assertEqual(result.returncode, 0, result.stderr)
        for missing in ("d_audio_contract.py", "d_audio_mrt2_contract.py", "d_ace_prepare.py", "d_ace_ssd.py"):
            path = engine / "provider" / missing
            original = path.read_bytes()
            path.unlink()
            rewrite_engine_manifest(engine, name)
            _prepared, rejected = self.prepare(self.root / (missing + "-missing"))
            self.assertNotEqual(rejected.returncode, 0)
            self.assertIn(missing, rejected.stderr)
            path.write_bytes(original)
            rewrite_engine_manifest(engine, name)

    def test_optional_wasi_python_uses_its_own_contract_and_embeds(self) -> None:
        name = "ChatPython.dengine"
        engine = self.inputs / name
        required = ("runner", "libwasmtime.dylib", "runtime/python.wasm",
                    "runtime/lib/python3.14/encodings/__init__.py", "runtime/lib/python3.14/csv.py",
                    "runtime/lib/python3.14/statistics.py", "runtime/lib/python3.14/d_result.py",
                    "LICENSE-CPython.txt", "LICENSE-Wasmtime.txt", "PROVENANCE.json",
                    "Licenses/SOURCES.json", "Licenses/wasi-libc.txt", "Licenses/wasi-apache.txt",
                    "Licenses/wasi-apache-llvm.txt", "Licenses/wasi-mit.txt", "Licenses/cloudlibc.txt",
                    "Licenses/musl.txt", "Licenses/dlmalloc.txt", "Licenses/compiler-rt.txt",
                    "Licenses/libmpdec.txt", "Licenses/expat.txt", "Licenses/hacl.txt")
        for relative in required:
            path = engine / relative
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text("fixture, not executable Python\n")
        (engine / "runner").chmod(0o755)
        manifest = {"schemaVersion": 1, "kind": "d-chat-python-wasi", "pythonVersion": "3.14.8",
                    "wasmtimeVersion": "49.0.2", "engine": "pulley64", "files": manifest_files(engine)}
        (engine / "engine.json").write_text(json.dumps(manifest))
        self.write_config({**{key: str(value) for key, value in self.engines.items()}, name: str(engine)})
        output, result = self.prepare()
        self.assertEqual(result.returncode, 0, result.stderr)
        destination = self.root / "app-resources" / "Engines"
        destination.parent.mkdir()
        embedded = self.run_cli(EMBED, "--prepared", output, "--destination", destination)
        self.assertEqual(embedded.returncode, 0, embedded.stderr)
        self.assertEqual((destination / name / "runtime/python.wasm").read_bytes(),
                         (engine / "runtime/python.wasm").read_bytes())
        notice = "Licenses/compiler-rt.txt"
        self.assertEqual((destination / name / notice).read_bytes(), (engine / notice).read_bytes())
        original_notice = (engine / notice).read_bytes()
        (engine / notice).write_bytes(b"changed notice")
        _, tampered = self.prepare(self.root / "tampered-notice")
        self.assert_failure(tampered)
        (engine / notice).unlink()
        manifest["files"] = manifest_files(engine)
        (engine / "engine.json").write_text(json.dumps(manifest))
        _, missing = self.prepare(self.root / "missing-notice")
        self.assert_failure(missing)
        self.assertIn(notice, missing.stderr)
        (engine / notice).write_bytes(original_notice)
        manifest["files"] = manifest_files(engine)
        manifest["engine"] = "native-host-python"
        (engine / "engine.json").write_text(json.dumps(manifest))
        _, rejected = self.prepare(self.root / "invalid-wasi-resources")
        self.assert_failure(rejected)

    def test_optional_external_video_is_explicit_verified_and_reusable(self) -> None:
        name = "ExternalVideoEngine.dengine"
        external = write_engine(self.inputs, name)
        values = {key: str(value) for key, value in self.engines.items()}
        values[name] = str(external)
        self.write_config(values)
        before = tree_snapshot(self.inputs)
        prepared, result = self.prepare()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(set(json.loads(result.stdout)["engines"]), set(values))
        destination = self.root / "native resources"
        first = self.run_cli(EMBED, "--prepared", prepared, "--destination", destination)
        self.assertEqual(first.returncode, 0, first.stderr)
        snapshot = tree_snapshot(destination)
        second = self.run_cli(EMBED, "--prepared", prepared, "--destination", destination)
        self.assertEqual(second.returncode, 0, second.stderr)
        self.assertEqual(tree_snapshot(destination), snapshot)
        self.assertEqual(tree_snapshot(self.inputs), before)
        (prepared / "Engines" / name / "native/h3").write_bytes(b"tampered")
        rejected = self.run_cli(EMBED, "--prepared", prepared, "--destination", self.root / "must not exist")
        self.assert_failure(rejected)
        self.assertFalse((self.root / "must not exist").exists())

    def test_external_video_requires_patch_records_gemma3_and_notices(self) -> None:
        name = "ExternalVideoEngine.dengine"
        external = write_engine(self.inputs, name)
        self.write_config({**{key: str(value) for key, value in self.engines.items()}, name: str(external)})
        for relative in EXTERNAL_FILES:
            with self.subTest(missing=relative):
                path = external / relative
                original = path.read_bytes()
                path.unlink()
                try:
                    rewrite_engine_manifest(external, name)
                    output, result = self.prepare()
                    self.assertIn(f"{name} engine manifest lacks required file: {relative}", self.assert_failure(result)["error"])
                    self.assertFalse(output.exists())
                finally:
                    path.write_bytes(original)
                    rewrite_engine_manifest(external, name)

    def test_prepared_external_dependency_cannot_bypass_notice_gate_with_a_valid_manifest(self) -> None:
        name = "ExternalVideoEngine.dengine"
        external = write_engine(self.inputs, name)
        unknown = external / "native/libs/libav-unknown.dylib"
        unknown.parent.mkdir(); unknown.write_bytes(b"controlled native dependency fixture")
        origin = external / "runtime-origin.json"
        metadata = json.loads(origin.read_text())
        metadata["nativeLibraries"] = [{"name": unknown.name, "sourceSHA256": digest(unknown)}]
        origin.write_text(json.dumps(metadata))
        rewrite_engine_manifest(external, name)
        self.write_config({**{key: str(value) for key, value in self.engines.items()}, name: str(external)})
        output, result = self.prepare()
        self.assertIn("native provenance differs: native notice is not registered: libav-unknown.dylib",
                      self.assert_failure(result)["error"])
        self.assertFalse(output.exists())

    def test_reuse_rejects_changed_input_even_when_config_is_unchanged(self) -> None:
        output, first = self.prepare()
        self.assertEqual(first.returncode, 0, first.stderr)
        changed = self.engines["AudioEngine.dengine"] / "provider/d_audio_backend.py"
        changed.write_text("valid but changed input\n", encoding="utf-8")
        rewrite_engine_manifest(self.engines["AudioEngine.dengine"], "AudioEngine.dengine")
        before = tree_snapshot(output)

        _same, second = self.prepare(output)
        report = self.assert_failure(second)
        self.assertIn("changed engine inputs", str(report["error"]))
        self.assertEqual(tree_snapshot(output), before)

    def test_semantically_identical_reformatted_config_reuses_output(self) -> None:
        output, first = self.prepare()
        self.assertEqual(first.returncode, 0, first.stderr)
        before = tree_snapshot(output)
        values = {name: str(self.engines[name]) for name in reversed(ENGINE_NAMES)}
        self.config.write_text(
            json.dumps({"engines": values, "schemaVersion": 1}, ensure_ascii=False, separators=(",", ":")),
            encoding="utf-8",
        )

        _same, second = self.prepare(output)
        self.assertEqual(second.returncode, 0, second.stderr)
        self.assertEqual(json.loads(second.stdout)["status"], "reused")
        self.assertEqual(tree_snapshot(output), before)

    def test_missing_engine_config_is_rejected(self) -> None:
        values = {name: str(path) for name, path in self.engines.items() if name != "PitchEngine.dengine"}
        self.write_config(values)
        output, result = self.prepare()
        self.assert_failure(result)
        self.assertFalse(output.exists())

    def test_bad_manifest_contract_is_rejected(self) -> None:
        manifest_path = self.engines["VideoEngine.dengine"] / "engine.json"
        value = json.loads(manifest_path.read_text(encoding="utf-8"))
        value["kind"] = "d-audio-engine"
        manifest_path.write_text(json.dumps(value), encoding="utf-8")
        output, result = self.prepare()
        report = self.assert_failure(result)
        self.assertIn("kind", str(report["error"]))
        self.assertFalse(output.exists())

    def test_input_manifest_hash_conflict_is_rejected(self) -> None:
        changed = self.engines["AudioEngine.dengine"] / "provider/d_audio_backend.py"
        changed.write_text("changed after manifest\n", encoding="utf-8")
        output, result = self.prepare()
        report = self.assert_failure(result)
        self.assertIn("differing", str(report["error"]))
        self.assertFalse(output.exists())

    def test_output_input_overlap_is_rejected_without_removal(self) -> None:
        marker = self.engines["PitchEngine.dengine"] / "keep.txt"
        marker.write_text("keep", encoding="utf-8")
        rewrite_engine_manifest(self.engines["PitchEngine.dengine"], "PitchEngine.dengine")
        output = self.engines["PitchEngine.dengine"] / "nested output"
        _target, result = self.prepare(output)
        self.assert_failure(result)
        self.assertEqual(marker.read_text(encoding="utf-8"), "keep")

    def test_external_and_absolute_symlinks_are_rejected(self) -> None:
        outside = self.root / "outside.txt"
        outside.write_text("outside", encoding="utf-8")
        link = self.engines["AudioEngine.dengine"] / "provider/escape"
        link.symlink_to(outside)
        output, result = self.prepare()
        report = self.assert_failure(result)
        self.assertIn("relative target", str(report["error"]))
        self.assertFalse(output.exists())

    def test_internal_python_framework_links_and_unicode_paths_are_preserved(self) -> None:
        engine = self.engines["AudioEngine.dengine"]
        framework = engine / "python/Python.framework"
        binary = framework / "Versions/3.12/Python"
        binary.parent.mkdir(parents=True)
        binary.write_bytes(b"framework binary fixture")
        (framework / "Versions/Current").symlink_to("3.12")
        (framework / "Python").symlink_to("Versions/Current/Python")
        unicode_file = engine / "vendor/资料 with space.txt"
        unicode_file.write_text("fixture", encoding="utf-8")
        rewrite_engine_manifest(engine, "AudioEngine.dengine")

        prepared, result = self.prepare()
        self.assertEqual(result.returncode, 0, result.stderr)
        copied_framework = prepared / "Engines/AudioEngine.dengine/python/Python.framework"
        self.assertTrue((copied_framework / "Versions/Current").is_symlink())
        self.assertEqual(os.readlink(copied_framework / "Versions/Current"), "3.12")
        self.assertTrue((copied_framework / "Python").is_symlink())
        self.assertTrue((prepared / "Engines/AudioEngine.dengine/vendor/资料 with space.txt").is_file())

    def test_embed_and_repeat_do_not_modify_files(self) -> None:
        prepared, result = self.prepare()
        self.assertEqual(result.returncode, 0, result.stderr)
        resources = self.root / "Build Product.app/Contents/Resources"
        resources.mkdir(parents=True)
        destination = resources / "Engines"
        first = self.run_cli(EMBED, "--prepared", prepared, "--destination", destination)
        self.assertEqual(first.returncode, 0, first.stderr)
        self.assertEqual(json.loads(first.stdout)["status"], "embedded")
        before = tree_snapshot(destination)

        second = self.run_cli(EMBED, "--prepared", prepared, "--destination", destination)
        self.assertEqual(second.returncode, 0, second.stderr)
        self.assertEqual(json.loads(second.stdout)["status"], "reused")
        self.assertEqual(tree_snapshot(destination), before)

    def test_embed_refuses_unknown_destination_entry_before_copy(self) -> None:
        prepared, result = self.prepare()
        self.assertEqual(result.returncode, 0, result.stderr)
        destination = self.root / "Build/Resources/Engines"
        destination.mkdir(parents=True)
        unknown = destination / "UnknownEngine.dengine"
        unknown.mkdir()
        marker = unknown / "keep.txt"
        marker.write_text("keep", encoding="utf-8")

        embedded = self.run_cli(EMBED, "--prepared", prepared, "--destination", destination)
        report = self.assert_failure(embedded)
        self.assertIn("unknown", str(report["error"]))
        self.assertEqual(marker.read_text(encoding="utf-8"), "keep")
        self.assertEqual({item.name for item in destination.iterdir()}, {"UnknownEngine.dengine"})

    def test_embed_validates_all_prepared_hashes_before_destination_write(self) -> None:
        prepared, result = self.prepare()
        self.assertEqual(result.returncode, 0, result.stderr)
        corrupted = prepared / "Engines/PitchEngine.dengine/provider/d_pitch_analysis_backend.py"
        corrupted.write_text("corrupt\n", encoding="utf-8")
        destination = self.root / "Build/Resources/Engines"
        destination.parent.mkdir(parents=True)

        embedded = self.run_cli(EMBED, "--prepared", prepared, "--destination", destination)
        report = self.assert_failure(embedded)
        self.assertIn("prepared resource validation failed", str(report["error"]))
        self.assertFalse(destination.exists())

    def test_embed_conflict_does_not_overwrite_existing_engine(self) -> None:
        prepared, result = self.prepare()
        self.assertEqual(result.returncode, 0, result.stderr)
        destination = self.root / "Build/Resources/Engines"
        destination.parent.mkdir(parents=True)
        first = self.run_cli(EMBED, "--prepared", prepared, "--destination", destination)
        self.assertEqual(first.returncode, 0, first.stderr)
        conflict = destination / "VideoEngine.dengine/provider/d_video_run.py"
        conflict.write_text("local unknown change\n", encoding="utf-8")

        second = self.run_cli(EMBED, "--prepared", prepared, "--destination", destination)
        report = self.assert_failure(second)
        self.assertIn("conflicts", str(report["error"]))
        self.assertEqual(conflict.read_text(encoding="utf-8"), "local unknown change\n")

    def test_existing_unknown_output_is_refused_without_cleanup(self) -> None:
        output = self.root / "resource set 输出"
        output.mkdir()
        marker = output / "keep.txt"
        marker.write_text("keep", encoding="utf-8")
        _target, result = self.prepare(output)
        self.assert_failure(result)
        self.assertEqual(marker.read_text(encoding="utf-8"), "keep")

    def test_closed_stdout_exits_two_after_successful_publication(self) -> None:
        prepare_output = self.root / "closed stdout prepared"
        prepared = self.run_cli_with_read_only_stream(
            PREPARE,
            ["--config", self.config, "--output", prepare_output],
            stream="stdout",
            close_stdout=True,
        )
        self.assertEqual(prepared.returncode, 2, prepared.stderr)
        self.assertTrue((prepare_output / "development-resources.json").is_file())

        reusable, normal = self.prepare(self.root / "closed stdout embed source")
        self.assertEqual(normal.returncode, 0, normal.stderr)
        destination = self.root / "Closed.app/Contents/Resources/Engines"
        destination.parent.mkdir(parents=True)
        embedded = self.run_cli_with_read_only_stream(
            EMBED,
            ["--prepared", reusable, "--destination", destination],
            stream="stdout",
            close_stdout=True,
        )
        self.assertEqual(embedded.returncode, 2, embedded.stderr)
        self.assertEqual({item.name for item in destination.iterdir()}, set(ENGINE_NAMES))

    def test_buffered_stdout_failure_exits_two_after_successful_publication(self) -> None:
        prepare_output = self.root / "buffered stdout prepared"
        prepared = self.run_cli_with_read_only_stream(
            PREPARE,
            ["--config", self.config, "--output", prepare_output],
            stream="stdout",
        )
        self.assertEqual(prepared.returncode, 2, prepared.stderr)
        self.assertTrue((prepare_output / "development-resources.json").is_file())

        reusable, normal = self.prepare(self.root / "buffered stdout embed source")
        self.assertEqual(normal.returncode, 0, normal.stderr)
        destination = self.root / "Buffered.app/Contents/Resources/Engines"
        destination.parent.mkdir(parents=True)
        embedded = self.run_cli_with_read_only_stream(
            EMBED,
            ["--prepared", reusable, "--destination", destination],
            stream="stdout",
        )
        self.assertEqual(embedded.returncode, 2, embedded.stderr)
        self.assertEqual({item.name for item in destination.iterdir()}, set(ENGINE_NAMES))

    def test_unwritable_error_stderr_does_not_mask_exit_two(self) -> None:
        values = {name: str(path) for name, path in self.engines.items() if name != "PitchEngine.dengine"}
        self.write_config(values)
        output = self.root / "stderr failure output"
        result = self.run_cli_with_read_only_stream(
            PREPARE,
            ["--config", self.config, "--output", output],
            stream="stderr",
        )
        self.assertEqual(result.returncode, 2, result.stdout)
        self.assertFalse(output.exists())

    def test_config_engine_path_with_nul_is_controlled_exit_two(self) -> None:
        values = {name: str(path) for name, path in self.engines.items()}
        values["AudioEngine.dengine"] = str(self.root / "existing parent" / "x\x00y")
        (self.root / "existing parent").mkdir()
        self.write_config(values)
        output, result = self.prepare()
        report = self.assert_failure(result)
        self.assertIn("NUL", str(report["error"]))
        self.assertFalse(output.exists())


class MediaPayloadTests(unittest.TestCase):
    def setUp(self):
        import importlib.util
        spec = importlib.util.spec_from_file_location("resource_media_fixture", PREPARE)
        self.core = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(self.core)
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name).resolve()
        self.nested = self.root / "Contents/Frameworks/helper.bundle/Contents/Resources"
        self.nested.mkdir(parents=True)

    @staticmethod
    def macho(dependency, command=0xC):
        name = (dependency.encode() + b"\0")
        name += b"\0" * (-len(name) % 8)
        size = 24 + len(name)
        header = struct.pack("<8I", 0xFEEDFACF, 0x100000C, 0, 6, 1, size, 0, 0)
        return header + struct.pack("<6I", command, size, 24, 0, 0, 0) + name

    def test_nested_paths_are_checked_even_without_executable_bits(self):
        for name in ("ffprobe", "FFmpeg-9.0.1", "libx264.165.dylib", "x265-4.2",
                     "libswscale.10.dylib", "libavutil.61.dylib", "old.patch"):
            with self.subTest(name=name):
                path = self.nested / name
                path.write_bytes(b"fixture")
                with self.assertRaises(self.core.ResourceError):
                    self.core.check_media_payload(self.root)
                path.unlink()
        (self.nested / "ffplay").mkdir()
        with self.assertRaisesRegex(self.core.ResourceError, "forbidden media"):
            self.core.check_media_payload(self.root)

    def test_renamed_tools_load_commands_and_universal_slices(self):
        path = self.nested / "renamed.data"
        first = self.macho("@loader_path/.dylibs/libavif.16.3.0.dylib")
        second = self.macho("@rpath/libavcodec.63.dylib", 0x80000018)
        fat = struct.pack(">2I", 0xCAFEBABE, 2)
        fat += struct.pack(">5I", 0x1000007, 3, 48, len(first), 3)
        fat += struct.pack(">5I", 0x100000C, 0, 48 + len(first), len(second), 3)
        for data in [self.macho("@loader_path/../hidden/libavformat.63.dylib"),
                     self.macho("@loader_path/LIBX265.216.dylib", 0xD),
                     fat + first + second,
                     first.ljust(1024 * 1024, b"\0") + b"ffprobe version 9.0",
                     first + b"x264_encoder_open_165\0"]:
            with self.subTest(size=len(data)):
                path.write_bytes(data)
                with self.assertRaisesRegex(self.core.ResourceError, "Mach-O"):
                    self.core.check_media_payload(self.root)

    def test_pillow_avif_and_own_python_libraries_remain_valid(self):
        (self.nested / "libavif.16.3.0.dylib").write_bytes(self.macho("@loader_path/libavif.16.3.0.dylib", 0xD))
        (self.nested / "_avif.so").write_bytes(self.macho("@loader_path/.dylibs/libavif.16.3.0.dylib"))
        (self.nested / "libtiff.dylib").write_bytes(self.macho("@loader_path/liblzma.5.dylib"))
        self.core.check_media_payload(self.root)

    def test_prepared_resource_gate_rechecks_all_engines_after_manifest_validation(self):
        resources = self.root / "prepared"
        engines = {name: write_engine(resources / "Engines", name)
                   for name in (*ENGINE_NAMES, "ExternalVideoEngine.dengine")}
        def refresh():
            inventory = {name: self.core.inspect_engine(path, name) for name, path in engines.items()}
            manifest = self.core._resource_manifest("b" * 64, inventory)
            (resources / self.core.RESOURCE_MANIFEST).write_text(json.dumps(manifest))
        refresh()
        self.core.validate_prepared(resources)
        name = "AudioEngine.dengine"
        (engines[name] / "vendor/renamed").write_bytes(self.macho("@rpath/libavfilter.12.dylib"))
        rewrite_engine_manifest(engines[name], name)
        refresh()
        with self.assertRaisesRegex(self.core.ResourceError, "Mach-O"):
            self.core.validate_prepared(resources)

    def test_h3_attribution_is_bound_even_if_manifest_is_rewritten(self):
        name = "ExternalVideoEngine.dengine"
        engine = write_engine(self.nested, name)
        self.core.inspect_engine(engine, name)
        (engine / "Licenses/h3-THIRD_PARTY_NOTICES.md").write_text("changed")
        rewrite_engine_manifest(engine, name)
        with self.assertRaisesRegex(self.core.ResourceError, "H3 notice identity"):
            self.core.inspect_engine(engine, name)


class ReleasePackagingTests(unittest.TestCase):
    def setUp(self):
        import importlib.util
        for name, source in (("core", PREPARE), ("build", REPOSITORY / "scripts/build-development-app.py")):
            spec = importlib.util.spec_from_file_location("release_fixture_" + name, source)
            module = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(module)
            setattr(self, name, module)
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name).resolve()
        self.arm = struct.pack("<8I", 0xFEEDFACF, 0x100000C, 0, 6, 0, 0, 0, 0)
        self.intel = struct.pack("<8I", 0xFEEDFACF, 0x1000007, 3, 6, 0, 0, 0, 0)
        table = struct.pack(">12I", 0xCAFEBABE, 2, 0x1000007, 3, 4096, 32, 12, 0x100000C, 0, 8192, 32, 12)
        self.fat = table.ljust(4096, b"\0") + self.intel.ljust(4096, b"\0") + self.arm

    def test_release_checks_main_and_nested_non_executable_code_debug_keeps_universal(self):
        main = self.root / "Contents/MacOS/D"
        nested = self.root / "Contents/Frameworks/Helper.bundle/Contents/Resources/opaque"
        for path in (main, nested):
            path.parent.mkdir(parents=True)
            path.write_bytes(self.arm)
        check = self.build._check_candidate_payload
        self.assertEqual(check(self.core, self.root, True), {p.relative_to(self.root) for p in (main, nested)})
        for path in (main, nested):
            for data in (self.fat, self.intel, self.arm[:12], self.arm[:8] + b"\x02" + self.arm[9:]):
                with self.subTest(path=path, header=data[:12]):
                    path.write_bytes(data)
                    check(self.core, self.root, False)
                    with self.assertRaisesRegex(self.core.ResourceError, "arm64.*" + path.name):
                        check(self.core, self.root, True)
            path.write_bytes(self.arm)
        main.write_bytes(b"not native")
        with self.assertRaisesRegex(self.build.BuildError, "main executable"):
            check(self.core, self.root, True)

    @unittest.skipUnless(sys.platform == "darwin", "uses Apple's lipo on synthetic Mach-O data")
    def test_release_extracts_verified_slice_and_refreshes_only_private_manifests(self):
        from unittest.mock import patch
        source = self.root / "source"
        engines = {name: write_engine(source / "Engines", name) for name in ENGINE_NAMES}
        # This fixture verifies a whole Xcode destination. Give each ordinary
        # generated provider its real pinned source but a tiny test interpreter.
        repo = PREPARE.resolve().parents[1]
        for package, (key, recipe, model_id) in self.core.shipping_processes(repo).items():
            contract = self.core.contracts_for([package])[package]
            addition = patch.dict(CONTRACTS, {package: tuple(contract[field] for field in
                                 ("kind", "providerScript", "vendorDirectory", "required"))})
            addition.start()
            self.addCleanup(addition.stop)
            engine = write_engine(source / "Engines", package)
            sources = self.core._process_sources(repo, key, recipe, model_id)
            for rel, origin in sources.items():
                (engine / rel).write_bytes(origin.read_bytes())
            rewrite_engine_manifest(engine, package)
            self.core.inspect_engine(engine, package)
            (engine / recipe["script"]).write_bytes(b"stale")
            rewrite_engine_manifest(engine, package)
            with self.assertRaisesRegex(self.core.ResourceError, "stale"):
                self.core.inspect_engine(engine, package)
            (engine / recipe["script"]).write_bytes(sources[recipe["script"]].read_bytes())
            rewrite_engine_manifest(engine, package)
            engines[package] = engine
        name = "AudioEngine.dengine"
        library = engines[name] / "vendor/opaque"
        library.write_bytes(self.fat)
        rewrite_engine_manifest(engines[name], name)
        inventory = {key: self.core.inspect_engine(path, key) for key, path in engines.items()}
        original = self.core._resource_manifest("a" * 64, inventory)
        (source / self.core.RESOURCE_MANIFEST).write_text(json.dumps(original))
        scan = self.core.ReleaseArchitectures(collect_universal=True)
        self.assertEqual(self.core.validate_prepared(source, inspect_macho=scan), original)
        self.assertEqual(scan.universal, [library.relative_to(source)])
        def preflight(configuration, resources):
            return subprocess.run(
                [sys.executable, "-IB", PREPARE.with_name("verify-development-resources.py"), "--prepared", resources],
                env=dict(os.environ, CONFIGURATION=configuration), capture_output=True, text=True, timeout=15)
        debug = preflight("Debug", source)
        self.assertEqual(debug.returncode, 0, debug.stderr)
        rejected = preflight("Release", source)
        self.assertEqual(rejected.returncode, 2)
        self.assertIn("arm64", rejected.stderr)

        run = subprocess.run
        for valid in (False, True):
            stage = self.root / ("success" if valid else "failure")
            shutil.copytree(source / "Engines", stage / "Engines")
            verified = []
            def simulate_signature(argv, **kwargs):
                if argv[0] != "/usr/bin/codesign":
                    return run(argv, **kwargs)
                self.assertEqual(argv[1:-1], ["--verify", "--strict"])
                self.assertTrue(kwargs["check"])
                verified.append(Path(argv[-1]).read_bytes())
                if not valid:
                    raise subprocess.CalledProcessError(1, argv)
                return subprocess.CompletedProcess(argv, 0)

            with patch.object(subprocess, "run", side_effect=simulate_signature):
                if valid:
                    result = self.build._thin_release_engines(self.core, stage, original, scan.universal)
                    self.assertNotEqual(result, original)
                    self.assertEqual(result, self.core.validate_prepared(stage))
                    self.assertEqual((stage / scan.universal[0]).read_bytes(), self.arm)
                else:
                    with self.assertRaises(subprocess.CalledProcessError):
                        self.build._thin_release_engines(self.core, stage, original, scan.universal)
                    self.assertFalse((stage / self.core.RESOURCE_MANIFEST).exists())
            self.assertEqual(verified, [self.arm])
            if valid:
                release = preflight("Release", stage)
                self.assertEqual(release.returncode, 0, release.stderr)
            self.assertEqual(self.core.validate_prepared(source), original)
            self.assertEqual(library.read_bytes(), self.fat)

    @unittest.skipUnless(sys.platform == "darwin", "uses plutil for Xcode and .strings files")
    def test_target_settings_and_candidate_metadata(self):
        from unittest.mock import patch
        def read(path):
            return plistlib.loads(subprocess.check_output(["/usr/bin/plutil", "-convert", "xml1", "-o", "-", REPOSITORY / path]))
        objects = read("D.xcodeproj/project.pbxproj")["objects"]
        app = next(obj for obj in objects.values() if obj["isa"] == "PBXNativeTarget" and obj["name"] == "D")
        configs = [objects[key] for key in objects[app["buildConfigurationList"]]["buildConfigurations"]]
        settings = {c["name"]: c["buildSettings"] for c in configs}
        self.assertEqual(settings["Release"]["ARCHS"], "arm64")
        self.assertNotIn("ARCHS", settings["Debug"])
        self.assertNotIn("INFOPLIST_KEY_NSHumanReadableCopyright", settings["Release"])
        identity = self.build._identity_settings(REPOSITORY, "preview")
        with patch.object(subprocess, "check_output", return_value="1798156800"):
            info = self.build._prepared_info(REPOSITORY / "D/Info.plist", "a" * 40, "b" * 40,
                                             settings=identity)
        self.assertEqual(info["LSApplicationCategoryType"], "public.app-category.graphics-design")
        self.assertEqual(info["NSHumanReadableCopyright"], "© 2026 D")
        self.assertNotIn("ITSAppUsesNonExemptEncryption", info)
        self.assertEqual(info["CFBundleDocumentTypes"][0]["LSHandlerRank"], "None")
        english = read("D/en.lproj/InfoPlist.strings")
        self.assertIn("removable", english["NSRemovableVolumesUsageDescription"].lower())


class CapacityAndCloneTests(unittest.TestCase):
    def setUp(self):
        import importlib.util
        spec = importlib.util.spec_from_file_location("resource_capacity_fixture", PREPARE)
        self.core = importlib.util.module_from_spec(spec); spec.loader.exec_module(self.core)
        self.temporary = tempfile.TemporaryDirectory(); self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name).resolve()

    def test_non_trial_target_requires_all_shipping_recipes_and_no_private_ones(self):
        from unittest.mock import patch
        core = self.core
        ordinary = dict.fromkeys(core.ENGINE_CONTRACTS, {})
        with patch.object(core, "shipping_processes", return_value={"live": ()}), \
             patch.object(core, "trial_processes", return_value={"dev": ()}):
            core.validate_trial_destination({"engines": dict(ordinary, live={})}, {})
            for invalid in (ordinary, dict(ordinary, dev={}), dict(ordinary, live={}, dev={})):
                with self.assertRaises(core.ResourceError):
                    core.validate_trial_destination({"engines": invalid}, {})

    def test_trial_copy_requires_a_matching_isolated_target(self):
        from unittest.mock import patch
        core = self.core
        names = dict.fromkeys(core.ENGINE_CONTRACTS, {})
        manifest = {"engines": dict(names, trial={})}
        validate = core.validate_trial_destination
        shipping = patch.object(core, "shipping_processes", return_value={})
        shipping.start()
        self.addCleanup(shipping.stop)
        validate({"engines": names}, {})
        sha = "1234abcd" * 5
        file = self.root / "Info.plist"
        info = dict(DBuildConfiguration="Release", DDeliveryChannel="local-preview", DSourceCommit=sha,
                    DResourceManifestSHA256=hashlib.sha256(json.dumps(manifest, sort_keys=True).encode()).hexdigest())
        file.write_bytes(plistlib.dumps(info))
        env = dict(CONFIGURATION="Release", INFOPLIST_FILE=str(file),
                   SWIFT_ACTIVE_COMPILATION_CONDITIONS="D_EXTENSION_QA",
                   PRODUCT_BUNDLE_IDENTIFIER="first-test.D.preview.extqav" + sha[:8])
        with patch.object(core, "trial_processes", return_value={"trial": ()}):
            validate(manifest, env)
            for changes in [dict(CONFIGURATION="Debug"), dict(SWIFT_ACTIVE_COMPILATION_CONDITIONS=""),
                            dict(PRODUCT_BUNDLE_IDENTIFIER="first-test.D"),
                            dict(PRODUCT_BUNDLE_IDENTIFIER="first-test.D.preview.extqav11111111")]:
                with self.assertRaises(core.ResourceError):
                    validate(manifest, {**env, **changes})
            with self.assertRaises(core.ResourceError):
                validate(manifest, {})
            with self.assertRaises(core.ResourceError):
                validate({"engines": names}, env)
            for changes in [dict(DResourceManifestSHA256=""), dict(DDeliveryChannel="store")]:
                file.write_bytes(plistlib.dumps({**info, **changes}))
                with self.assertRaises(core.ResourceError):
                    validate(manifest, env)

    def test_shared_container_adds_peaks_before_any_write(self):
        from unittest.mock import patch
        with patch.object(self.core, "space_identity", return_value=("same-apfs", 100)):
            with self.assertRaisesRegex(self.core.ResourceError, "insufficient"):
                self.core.require_space([(self.root / "cache", {"compile": 60}), (self.root / "copy", {"publish": 50})])
        self.assertEqual(list(self.root.iterdir()), [])
        with patch.object(self.core, "space_identity", side_effect=[("external", 100), ("internal", 100)]):
            self.assertEqual(len(self.core.require_space([(self.root / "a", {"compile": 60}), (self.root / "b", {"copy": 50})])), 2)

    def test_failed_clone_rechecks_full_copy_cost_without_touching_source(self):
        from unittest.mock import patch
        source = self.root / "source"; source.mkdir(); (source / "data").write_bytes(b"a" * 20000)
        target = self.root / "target"
        budgets = []
        def space(rows):
            budgets.append(rows)
            if "fullCopy" in rows[0][1]: raise self.core.ResourceError("full copy too large")
            return []
        def failed(argv, **kw):
            target.mkdir(); (target / "partial").write_bytes(b"x")
            return subprocess.CompletedProcess(argv, 1, b"", b"clone unavailable")
        with patch.object(self.core.sys, "platform", "darwin"), patch.object(self.core, "require_space", side_effect=space), patch.object(self.core.subprocess, "run", side_effect=failed):
            with self.assertRaisesRegex(self.core.ResourceError, "full copy"):
                self.core.copy_tree_bounded(source, target)
        self.assertFalse(target.exists()); self.assertEqual((source / "data").stat().st_size, 20000)
        self.assertEqual(budgets[-1][0][1]["fullCopy"], 20000)

    def test_portable_copy_is_independent_and_preserves_symlinks(self):
        from unittest.mock import patch
        source = self.root / "source"; source.mkdir(); (source / "data").write_bytes(b"original")
        (source / "link").symlink_to("data")
        target = self.root / "copy"
        with patch.object(self.core.sys, "platform", "linux"):
            result = self.core.copy_tree_bounded(source, target)
        self.assertEqual(result["method"], "full-copy")
        self.assertTrue((target / "link").is_symlink())
        (source / "data").write_bytes(b"changed")
        self.assertEqual((target / "data").read_bytes(), b"original")
        with self.assertRaises(self.core.ResourceError): self.core.copy_tree_bounded(source, target)


if __name__ == "__main__":
    unittest.main()
