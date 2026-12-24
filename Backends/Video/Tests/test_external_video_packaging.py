"""CPU fixtures for the copied-source and native dependency boundaries."""
import hashlib
import copy
import importlib.util
import io
import json
import os
from pathlib import Path
import tarfile
import tempfile
import unittest
from unittest import mock

PATH = Path(__file__).resolve().parents[1] / "Packaging/prepare_external_video_engine.py"
spec = importlib.util.spec_from_file_location("external_packaging", PATH)
packaging = importlib.util.module_from_spec(spec)
spec.loader.exec_module(packaging)


class ExternalPackagingTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(dir=os.environ["TMPDIR"], prefix="packaging-")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)

    def sources(self, *, metadata=False):
        site = self.root / "site"
        video = self.root / "video"
        patch = video / "Adapters/Patches/ltx-reject-token-truncation.json"
        patch.parent.mkdir(parents=True)
        patch.write_text(json.dumps({"files": []}))
        (patch.parent / "ltx25-gemma4-streaming.json").write_text(json.dumps({"files": []}))
        (patch.parent / "ltx23-gemma3-streaming.json").write_text(json.dumps({"files": []}))
        archive = self.root / "fixture.tar.gz"
        with tarfile.open(archive, "w:gz") as bundle:
            for number in range(50):
                package = "ltx_core_mlx" if number < 25 else "ltx_pipelines_mlx"
                folder = "ltx-core-mlx" if number < 25 else "ltx-pipelines-mlx"
                name = f"{package}/part{number}.py"
                data = f"VALUE = {number}\n".encode()
                if metadata and number == 0:
                    name = packaging.LTX_STUB
                if metadata and 25 <= number < 28:
                    name = packaging.LTX_IMPORTERS[number - 25]
                    data += b"from ltx_core_mlx.utils.ffmpeg import probe_video_info\n"
                path = site / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(data)
                info = tarfile.TarInfo(f"fixture/packages/{folder}/src/{name}")
                info.size = len(data)
                bundle.addfile(info, io.BytesIO(data))
        real_hash = packaging.core._sha256
        def digest(path):
            if Path(path) == archive:
                return "99a789280172bfc51c4e4b455e29f55c8b467ac2305131bcf9fe5750a3b03d0e"
            return real_hash(path)
        source_digest = mock.patch.object(packaging.core, "_sha256", side_effect=digest)
        source_digest.start()
        self.addCleanup(source_digest.stop)
        return archive, site, video

    def test_exact_source_set_and_changed_copied_bytes(self):
        archive, site, video = self.sources()
        self.assertEqual(packaging.verify_ltx_source(archive, site, video), 50)
        (site / "ltx_core_mlx/part0.py").write_text("CHANGED = True")
        with self.assertRaisesRegex(packaging.core.PackagingError, "differs from pinned"):
            packaging.verify_ltx_source(archive, site, video)

    def test_extra_importable_directory_cannot_shadow_verified_module(self):
        archive, site, video = self.sources()
        shadow = site / "ltx_pipelines_mlx/cli/__init__.py"
        shadow.parent.mkdir()
        shadow.write_text("raise RuntimeError('shadow')")
        with self.assertRaisesRegex(packaging.core.PackagingError, "file set differs"):
            packaging.verify_ltx_source(archive, site, video)

    def test_patched_source_must_match_both_pinned_before_and_installed_after(self):
        archive, site, video = self.sources()
        original = (site / "ltx_core_mlx/part0.py").read_bytes()
        replacement = b"VALUE = 51\n"
        entry = {"path": "packages/ltx-core-mlx/src/ltx_core_mlx/part0.py",
                 "before_sha256": hashlib.sha256(original).hexdigest(),
                 "after_sha256": hashlib.sha256(replacement).hexdigest()}
        record = video / "Adapters/Patches/ltx25-gemma4-streaming.json"
        record.write_text(json.dumps({"files": [entry]}))
        with self.assertRaisesRegex(packaging.core.PackagingError, "differs from pinned"):
            packaging.verify_ltx_source(archive, site, video)
        (site / "ltx_core_mlx/part0.py").write_bytes(replacement)
        self.assertEqual(packaging.verify_ltx_source(archive, site, video), 50)
        entry["before_sha256"] = "0" * 64
        record.write_text(json.dumps({"files": [entry]}))
        with self.assertRaisesRegex(packaging.core.PackagingError, "baseline differs"):
            packaging.verify_ltx_source(archive, site, video)

    def test_native_notice_covers_every_observed_dependency_and_exact_source(self):
        source = packaging.Path(packaging.__file__).resolve().parent / 'Licenses/native'
        records = json.loads((source / 'SOURCES.json').read_text())
        complete = [row for record in records for row in record['binaries']]
        unique = {row['name']: row for row in complete}
        staging = self.root / 'native-notice-complete'
        packaging.install_native_notices(staging, list(unique.values()))
        self.assertTrue((staging / 'Licenses/native/SOURCES.json').is_file())
        with self.assertRaisesRegex(packaging.core.PackagingError, 'not registered'):
            packaging.install_native_notices(self.root / 'unknown', list(unique.values()) + [
                {'name': 'unlisted-dependency.dylib', 'sourceSHA256': '0' * 64}])
        first = dict(next(iter(unique.values()))); first['sourceSHA256'] = '0' * 64
        with self.assertRaisesRegex(packaging.core.PackagingError, 'source identity differs'):
            packaging.install_native_notices(self.root / 'wrong-source', [first])
        with self.assertRaisesRegex(packaging.core.PackagingError, 'duplicate'):
            packaging.install_native_notices(self.root / 'duplicate', [first, first])

    def test_prepared_native_contract_matches_registry_inventory_and_licenses(self):
        folder = PATH.parent / "Licenses/native"
        records = json.loads((folder / "SOURCES.json").read_text())
        libraries = [row for record in records for row in record["binaries"]]
        self.assertEqual({row["name"] for row in libraries},
                         {"libssl.3.dylib", "libcrypto.3.dylib", "liblzma.5.dylib"})
        files = {"native/libs/" + row["name"]: "f" * 64 for row in libraries}
        for record in records:
            files.update({"Licenses/native/" + notice["path"]: notice["sha256"] for notice in record["notices"]})
        validate = packaging._native_contract.validate_native_libraries
        validate(libraries, records, files=files)
        with self.assertRaisesRegex(ValueError, "inventory differs"):
            validate(libraries, records, files={**files, "native/libs/hidden.dylib": "0" * 64})
        with self.assertRaisesRegex(ValueError, "inventory differs"):
            validate(libraries, records, files={k: v for k, v in files.items() if k != "native/libs/libssl.3.dylib"})
        with self.assertRaisesRegex(ValueError, "notice file identity"):
            validate(libraries, records, files={**files, "Licenses/native/xz-5.8.3/COPYING": "0" * 64})
        forged = copy.deepcopy(records)
        forged[0]["binaries"][0]["sourceSHA256"] = "0" * 64
        with self.assertRaisesRegex(ValueError, "registry identity"):
            validate(libraries, forged, files=files)
        with self.assertRaisesRegex(ValueError, "unreferenced"):
            validate([], records, files={})
        staging = self.root / "without-homebrew"
        packaging.install_native_notices(staging, [])
        self.assertEqual(json.loads((staging / "Licenses/native/SOURCES.json").read_text()), [])

    def test_h3_notices_include_original_ccv_attribution(self):
        for name, filename in [("LICENSE", "h3-MIT.txt"), ("THIRD_PARTY_NOTICES.md", "h3-THIRD_PARTY_NOTICES.md")]:
            (self.root / name).write_bytes((PATH.parent / "Licenses" / filename).read_bytes())
        staging = self.root / "engine"
        packaging.install_h3_notices(staging, self.root)
        self.assertIn("Copyright (c) 2010, Liu Liu", (staging / "Licenses/h3-THIRD_PARTY_NOTICES.md").read_text())
        (self.root / "THIRD_PARTY_NOTICES.md").write_text("changed")
        with self.assertRaisesRegex(packaging.core.PackagingError, "H3 notice differs"):
            packaging.install_h3_notices(self.root / "different", self.root)

    def test_prior_interpreter_reuse_requires_the_original_inventory(self):
        engine = self.root / "ExternalVideoEngine.dengine"
        python = engine / "python"
        interpreter = python / "bin/python3"
        interpreter.parent.mkdir(parents=True)
        interpreter.write_bytes(b"existing Python")
        manifest = packaging.core._manifest(engine)
        manifest["kind"] = "d-external-video-engine"
        (engine / "engine.json").write_text(json.dumps(manifest))
        self.assertEqual(packaging.python_executable(python), interpreter)
        interpreter.write_bytes(b"changed")
        with self.assertRaisesRegex(packaging.core.PackagingError, "pre-sign verification"):
            packaging.python_executable(python)

    def test_copy_adapters_keeps_json_and_license_only_from_patches(self):
        source = self.root / "Adapters/Patches"
        source.mkdir(parents=True)
        names = {*packaging.LTX_RAW_PATCHES, "h3-raw.json", "LTX-MIT-LICENSE.txt"}
        for name in names:
            (source / name).write_text(name)
            if name.endswith(".json"):
                (source / name).with_suffix(".patch").write_text("-removed")
        provider = self.root / "provider"
        packaging.copy_adapters(self.root, provider)
        self.assertEqual({path.name for path in (provider / "Patches").iterdir()}, names)

    def test_raw_patch_requires_ordered_baseline_and_verifies_actual_staging(self):
        archive, site, video = self.sources()
        path = site / "ltx_core_mlx/part0.py"
        initial = path.read_bytes()
        base, raw = b"old patch", b"raw output"
        def record(name, before, after):
            entry = {"path": "packages/ltx-core-mlx/src/ltx_core_mlx/part0.py",
                     "before_sha256": hashlib.sha256(before).hexdigest(),
                     "after_sha256": hashlib.sha256(after).hexdigest()}
            (video / "Adapters/Patches" / name).write_text(json.dumps({"files": [entry]}))
        record("ltx23-gemma3-streaming.json", initial, base)
        record("ltx-raw.json", base, raw)
        patches = mock.Mock()
        with self.assertRaisesRegex(packaging.core.PackagingError, "differs from pinned"):
            packaging.install_raw_ltx(archive, site, video, patches)
        patches.apply_ltx.assert_not_called()
        path.write_bytes(base)
        with self.assertRaisesRegex(packaging.core.PackagingError, "differs from pinned"):
            packaging.install_raw_ltx(archive, site, video, patches)
        patches.apply_ltx.assert_called_once_with(site, video)
        patches.apply_ltx.side_effect = lambda *args: path.write_bytes(raw)
        self.assertEqual(packaging.install_raw_ltx(archive, site, video, patches), 50)
        record("ltx-raw.json", initial, raw)
        with self.assertRaisesRegex(packaging.core.PackagingError, "Ordered LTX"):
            packaging.verify_ltx_source(archive, site, video, raw=True)

    def test_metadata_relocation_checks_stub_and_rederives_imports_from_archive(self):
        archive, site, video = self.sources(metadata=True)
        old = site / packaging.LTX_STUB
        digest = hashlib.sha256(b"# tool-free stub\n").hexdigest()
        entry = {"path": "packages/ltx-core-mlx/src/" + packaging.LTX_STUB,
                 "before_sha256": packaging.core._sha256(old), "after_sha256": digest}
        (video / "Adapters/Patches/ltx-raw.json").write_text(json.dumps({"files": [entry]}))
        with self.assertRaisesRegex(packaging.core.PackagingError, "metadata module"):
            packaging.relocate_ltx_metadata(site)
        old.write_bytes(b"# tool-free stub\n")
        with mock.patch.object(packaging, "LTX_STUB_SHA256", digest):
            record = packaging.relocate_ltx_metadata(site)
        self.assertEqual(len(record["imports"]), 3)
        self.assertFalse(old.exists())
        self.assertEqual(packaging.verify_ltx_source(archive, site, video, raw=True, relocated=True), 50)
        packaging._native_contract.check_media_payload(site)
        path = site / packaging.LTX_IMPORTERS[0]
        self.assertIn("from ltx_core_mlx.utils.media_info import probe_video_info", path.read_text())
        path.write_text(path.read_text() + "# tampered\n")
        with self.assertRaisesRegex(packaging.core.PackagingError, "differs from pinned"):
            packaging.verify_ltx_source(archive, site, video, raw=True, relocated=True)

    def test_native_executable_path_is_not_python_bin(self):
        native = self.root / "native/h3"
        native.parent.mkdir()
        native.write_bytes(b"fixture")
        wrong = self.root / "python/bin/libs/dependency.dylib"
        wrong.parent.mkdir(parents=True)
        wrong.write_bytes(b"fixture")
        def command(argv):
            return "\t@executable_path/libs/dependency.dylib (compatibility version 1.0.0)\n" if argv[1] == "-L" else ""
        with mock.patch.object(packaging.signing, "_is_mach_o", side_effect=lambda p: p == native), \
             mock.patch.object(packaging, "command", side_effect=command):
            with self.assertRaisesRegex(packaging.core.PackagingError, "Unresolved"):
                packaging.verify_relocated_dependencies(self.root)
            right = self.root / "native/libs/dependency.dylib"
            right.parent.mkdir()
            right.write_bytes(b"fixture")
            packaging.verify_relocated_dependencies(self.root)


if __name__ == "__main__":
    unittest.main()
