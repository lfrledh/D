"""A missing declaration must fail even when a registry is regenerated."""
import json
import runpy
import shutil
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
RULES = runpy.run_path(ROOT / "scripts/check-model-support.py")


class SupportTests(unittest.TestCase):
    def test_loss(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for relative in [RULES["FLOOR"], RULES["INDEX"] / "declared-engine-index.json",
                             RULES["INDEX"] / "release-model-catalog.json",
                             Path("Backends/MLX/Sources/DInferenceCLI/CommandInvocation.swift"),
                             Path("Backends/MLX/Package.swift"), Path("Engines/_host/Registry/EngineIndex.generated.swift")]:
                (root / relative).parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(ROOT / relative, root / relative)
            for pattern in ["Models/*/model.json", "Engines/*/engine.json", "Engines/*/Sources/*Deployment.swift"]:
                for path in ROOT.glob(pattern):
                    target = root / path.relative_to(ROOT)
                    target.parent.mkdir(parents=True, exist_ok=True)
                    shutil.copyfile(path, target)
            check = RULES["check"]
            check(root)
            manifest = root / "Backends/MLX/Package.swift"
            original = manifest.read_text()
            for edge in ['] + adapters,', '] + sharedTargets +', '+ engineTargets +', 'try sharedDependencies(for: $0.path)', '"DMLXBackend", "DCompiledEngines"']:
                self.assertIn(edge, original)
                manifest.write_text(original.replace(edge, "]"))
                with self.assertRaisesRegex(ValueError, "missing compiled adapters"):
                    check(root)
                manifest.write_text(original)
            index = root / RULES["INDEX"] / "declared-engine-index.json"
            for field in ["profile", "preparation"]:
                data = json.loads(index.read_bytes())
                spec = next(x for x in data["models"] if
                            (x["engine"]["config"].get("profile") if field == "profile" else x["preparation"]))
                declaration = root / "Models" / spec["id"] / "model.json"
                if field == "profile":
                    spec["engine"]["config"]["profile"] += "-other"
                else:
                    spec["preparation"] = []
                index.write_text(json.dumps(data))
                declaration.write_text(json.dumps(spec))
                with self.assertRaisesRegex(ValueError, "missing or changed"):
                    check(root)
                for path in [declaration, index]:
                    shutil.copyfile(ROOT / path.relative_to(root), path)
            model = next(root.glob("Models/*/model.json"))
            model.unlink()
            with self.assertRaises(FileNotFoundError) as failure:
                check(root)
            self.assertEqual(Path(failure.exception.filename), model)
            shutil.copyfile(ROOT / model.relative_to(root), model)
            floor = root / RULES["FLOOR"]
            lines = floor.read_text().splitlines()
            floor.write_text("\n".join(lines[:-1]) + "\n")
            with self.assertRaisesRegex(ValueError, "row missing"):
                check(root)
