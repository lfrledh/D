"""Registration conflicts must fail before signing, without losing historical declarations."""
import hashlib
import json
import runpy
import tempfile
import unittest
from pathlib import Path

compiler = runpy.run_path(str(Path(__file__).resolve().parents[1] / "generate-text-nodes.py"))


class RegisteredBackends(unittest.TestCase):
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
