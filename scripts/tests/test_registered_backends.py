"""Registration conflicts must fail before signing, without losing historical declarations."""
import hashlib
import json
import re
import runpy
import tempfile
import unittest
from pathlib import Path

compiler = runpy.run_path(str(Path(__file__).resolve().parents[1] / "generate-text-nodes.py"))


class RegisteredBackends(unittest.TestCase):
    def test_r51_runtime_reservations_and_factory_names(self):
        engines = compiler["RESERVED_BACKEND_IDS"]
        self.assertIsInstance(engines, frozenset)
        # Freeze the original identities, not the maximum number of engines.
        # Reservations for additional packages must still agree exactly with
        # the descriptors discovered independently below.
        release = {
            "mlx.text", "mlx.vlm.qwen35", "mlx.image.flux2-klein", "mlx.image.flux2-dev",
            "mlx.audio.sa3", "mlx.audio.mrt2", "mlx.audio.ace15xl", "cpu.pitch.swift-f0",
            "mlx.video.wan21", "mlx.video.external",
            "local.video.minimax-h3-fl2va-bf16-full-v1", "local.video.ltx-2.3-dev-bf16-full-v1",
            "local.video.ltx-2.3-dev-q8-gemma3-q4-test-v1", "local.video.ltx-2.5-dev-bf16-full-v1",
        }
        self.assertEqual(len(release), 14)
        self.assertLessEqual(release, engines)
        self.assertLessEqual({"mlx.text", "mlx.vlm.qwen35", "mlx.image.flux2-klein"}, engines)
        self.assertIn("qwen2", compiler["FACTORIES"])
        # Compare against actual backend declarations, not a second list of IDs.
        root = compiler["ROOT"]
        sources = root / "Backends/MLX/Sources/DMLXBackend"
        fixed = {name for file in sources.glob("*.swift")
                 for name in re.findall(r'BackendDescriptor\(\s*id:\s*"([^"]+)"', file.read_text())}
        for package in sorted((root / "Engines").glob("*/engine.json")):
            identity = json.loads(package.read_text())["id"]
            declared = []
            for file in (package.parent / "Sources").rglob("*.swift"):
                swift = file.read_text()
                declared.extend(re.findall(r'BackendDescriptor\(\s*id:\s*"([^"]+)"', swift))
                if re.search(r'BackendDescriptor\(\s*id:\s*id\s*,', swift):
                    declared.extend(re.findall(r'static let id = "([^"]+)"', swift))
            self.assertEqual(declared, [identity], package)
            self.assertNotIn(identity, fixed)
            self.assertIn(identity, compiler["RESERVED_MODULE_BACKEND_IDS"])
            fixed.add(identity)
        catalog = json.loads((root / compiler["CATALOG"]).read_text())
        external = {"local.video." + item["workflowIdentity"][6:].split("@")[0]
                    for item in catalog["entries"]
                    if item.get("workflowIdentity", "").startswith("video:") and "@" in item["workflowIdentity"]}
        self.assertEqual(engines, fixed | external)

    def test_two_models_one_signed_implementation(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            entries = []
            for n in (1, 2):
                ident = f"module-{n}"
                file = root / "ModelNodes" / "Image" / ident / "module.json"
                file.parent.mkdir(parents=True)
                files = [dict(path="kernel.bin", size=32, digestAlgorithm="sha256", sha256=str(n)*64)]
                spec = dict(backendID="org.test.cpu", version="1.0", device="CPU", precision="F32",
                            recipe="kernel-v1", offered=True, operationVersion=1, operation="d.image.generate",
                            identity="image:" + str(n)*40,
                            filesSHA256=hashlib.sha256(json.dumps(files, sort_keys=True, separators=(",", ":")).encode()).hexdigest())
                file.write_text(json.dumps(spec))
                entries.append(dict(id=ident, title=ident, workflowIdentity=spec["identity"], revision=str(n)*40,
                                    repository="test/" + ident, workflowProfileID=spec["operation"],
                                    provenance=file.relative_to(root).as_posix(), files=files))
            def registrations():
                return [e["id"] for e, _ in compiler["image_modules"](root, entries)]
            self.assertEqual(registrations(), ["module-1", "module-2"])
            file.write_text(json.dumps(dict(spec, version="2.0")))
            with self.assertRaisesRegex(ValueError, "org.test.cpu.*module-1.*module-2"):
                registrations()
            file.write_text(json.dumps(dict(spec, version="2.0", offered=False)))
            self.assertEqual(registrations(), ["module-1", "module-2"])
