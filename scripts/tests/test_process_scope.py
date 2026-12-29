"""Fail the shipping check even when a development runtime is an empty directory."""
import json
from pathlib import Path
import plistlib
import runpy
import tempfile
import unittest

SCOPE = runpy.run_path(str(Path(__file__).resolve().parents[1] / "check-release-scope.py"))


class ProcessScopeTests(unittest.TestCase):
    def test_unrequested_resources(self):
        for generated in (True, False):
            with self.subTest(process=generated), tempfile.TemporaryDirectory() as folder:
                root = Path(folder)
                source = root / "Engines" / "probe" / "Sources"
                source.mkdir(parents=True)
                if generated:
                    (source.parent / "process.json").write_text('{"factory":"ProbeEngine"}')
                syntax = "EnginePackageLayout(\n  " if generated else ".init("
                (source / "ProbeEngineDeployment.swift").write_text(
                    'extension ProbeEngine: EngineFactory {\n' + syntax + 'directory: "ProbeEngine.dengine")\n}')
                contents = root / "Contents"
                resources = contents / "Resources"
                resources.mkdir(parents=True)
                (contents / "Info.plist").write_bytes(plistlib.dumps(
                    dict(DBuildConfiguration="Release", CFBundleExecutable="App", DSourceCommit="probe")))
                (contents / "MacOS").mkdir()
                (contents / "MacOS/App").write_bytes(b"unrelated")
                index = dict(models=[], engines=[dict(id="probe", developmentOnly=True)])
                for name in ("engine-catalog.json", "declared-engine-index.json"):
                    (resources / name).write_text(json.dumps(index))
                (resources / "release-model-catalog.json").write_text('{"entries":[]}')
                verify = SCOPE["verify"]
                previous = verify.__globals__["ROOT"]
                try:
                    verify.__globals__["ROOT"] = root
                    verify(root)
                    (resources / "ProbeEngine.dengine").mkdir()
                    with self.assertRaisesRegex(ValueError, "unexpected runtime"):
                        verify(root)
                finally:
                    verify.__globals__["ROOT"] = previous
