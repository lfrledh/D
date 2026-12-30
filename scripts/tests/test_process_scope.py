"""Fail the shipping check even when a development runtime is an empty directory."""
import json
from pathlib import Path
import plistlib
import runpy
import tempfile
import unittest

SCOPE = runpy.run_path(str(Path(__file__).resolve().parents[1] / "check-release-scope.py"))


class ProcessScopeTests(unittest.TestCase):
    def test_isolated_trial_stays_at_pinned_source_and_requires_its_own_factory(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            contents = root / "Contents"
            resources = contents / "Resources"
            resources.mkdir(parents=True)
            (contents / "MacOS").mkdir()
            binary = contents / "MacOS/App"
            programs = " ".join(sorted(SCOPE["EXTENSION_PROGRAMS"]))
            index = dict(engines=[], models=[])
            programs += "\0DAdapterLiveFactory\0LiveFactory\0"
            for name in ["One", "Two", "Live"]:
                engine = name.lower()
                place = root / "Engines" / engine / "Sources"
                place.mkdir(parents=True)
                (place / ((name + "Factory" if name == "Live" else name) + "Deployment.swift")).write_text(
                    "extension " + name + "Factory: EngineFactory {\n}")
                index["engines"].append(dict(id=engine, developmentOnly=(name != "Live"), mode="native"))
            index["models"].append(dict(id="enabled", engine=dict(id="one"),
                extensionTrial=True, offered=False, preparation=[]))
            index["models"].append(dict(id="hidden", engine=dict(id="two"), offered=False))
            for resource in ["engine-catalog.json", "declared-engine-index.json"]:
                (resources / resource).write_text(json.dumps(index))
            (resources / "release-model-catalog.json").write_text('{"entries":[]}')
            info = dict(DBuildConfiguration="Release", CFBundleExecutable="App",
                        DSourceCommit="abcde123" * 5, DDeliveryChannel="local-preview",
                        CFBundleIdentifier="first-test.D.preview.extqavabcde123")
            plist = contents / "Info.plist"
            plist.write_bytes(plistlib.dumps(info))
            verify = SCOPE["verify"]
            old = verify.__globals__["ROOT"]
            try:
                verify.__globals__["ROOT"] = root
                for name in ["engine-catalog.json", "declared-engine-index.json"]:
                    (resources / name).write_text(json.dumps({**index, "models": []}))
                with self.assertRaisesRegex(ValueError, "no selected"):
                    verify(root)
                for name in ["engine-catalog.json", "declared-engine-index.json"]:
                    (resources / name).write_text(json.dumps(index))
                binary.write_text(programs)
                with self.assertRaisesRegex(ValueError, "missing selected trial"):
                    verify(root)
                binary.write_text(programs + "\0OneFactory\0")
                verify(root)
                binary.write_text(programs + "\0OneFactory\0TwoFactory\0")
                with self.assertRaisesRegex(ValueError, "TwoFactory"):
                    verify(root)
                binary.write_text("OneFactory")
                info.update(CFBundleIdentifier="first-test.D.preview.extqav00000000")
                plist.write_bytes(plistlib.dumps(info))
                with self.assertRaisesRegex(ValueError, "source"):
                    verify(root)
                info.update(CFBundleIdentifier="first-test.D.preview.other")
                plist.write_bytes(plistlib.dumps(info))
                with self.assertRaisesRegex(ValueError, "OneFactory"):
                    verify(root)
                for channel in ["local-preview", "store"]:
                    options = {}
                    if channel == "store":
                        options["store_commit"] = info["DSourceCommit"]
                        with self.assertRaisesRegex(ValueError, "store package"):
                            verify(root, **options)
                        info = dict(CFBundleExecutable=info["CFBundleExecutable"], CFBundleIdentifier="example.Studio")
                    plist.write_bytes(plistlib.dumps(info))
                    binary.write_text(programs)
                    verify(root, **options)
                    for symbol in ("LiveFactory", "DAdapterLiveFactory"):
                        binary.write_text(programs.replace("\0" + symbol + "\0", "\0"))
                        with self.assertRaisesRegex(ValueError, symbol):
                            verify(root, **options)
                    binary.write_text(programs.replace("d.image.layer", ""))
                    with self.assertRaisesRegex(ValueError, "missing extension operations"):
                        verify(root, **options)
                    binary.write_text(programs + "\0OneFactory\0")
                    with self.assertRaisesRegex(ValueError, "OneFactory"):
                        verify(root, **options)
            finally:
                verify.__globals__["ROOT"] = old

    def test_shipping_process_requires_exact_declaration_even_without_trial_flag(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            src = root / "Engines/probe/Sources"
            src.mkdir(parents=True)
            (src / "ExampleDeployment.swift").write_text(
                'extension Example: EngineFactory {\nBackendDescriptor(id: "probe", version: "1")\n'
                'EnginePackageLayout(directory: "Example.dengine")\n}')
            (src.parent / "process.json").write_text(json.dumps(
                dict(factory="Example", script="provider/live.py", dependencies=[])))
            c = root / "Contents"
            r = c / "Resources"
            r.mkdir(parents=True)
            (c / "Info.plist").write_bytes(plistlib.dumps(
                dict(DBuildConfiguration="Release", CFBundleExecutable="App", DSourceCommit="fixture")))
            (c / "MacOS").mkdir()
            (c / "MacOS/App").write_text(" ".join(SCOPE["EXTENSION_PROGRAMS"]) + "\0DAdapterExample\0Example\0")
            catalog = dict(engines=[dict(id="probe", mode="subprocess")],
                           models=[dict(id="wave", engine=dict(id="probe"), offered=True)])
            for name in ("engine-catalog.json", "declared-engine-index.json"):
                (r / name).write_text(json.dumps(catalog))
            (r / "release-model-catalog.json").write_text('{"entries":[]}')
            original = root / "Models/wave/model.json"
            original.parent.mkdir(parents=True)
            original.write_bytes(b'{"id":"wave"}')
            verify = SCOPE["verify"]
            from unittest.mock import patch
            with patch.dict(verify.__globals__, ROOT=root):
                with self.assertRaisesRegex(ValueError, "missing, moved"):
                    verify(root)
                dest = r / "Engines/Example.dengine"
                for name in ["python/bin/python3", "provider/live.py", "provider/d_audio_access.py", "model.json"]:
                    f = dest / name
                    f.parent.mkdir(parents=True, exist_ok=True)
                    f.write_bytes(b"test")
                for source in (src.parent / "Python/live.py", root / "Backends/Audio/Python/d_audio_access.py"):
                    source.parent.mkdir(parents=True, exist_ok=True)
                    source.write_bytes(b"test")
                with self.assertRaisesRegex(ValueError, "stale embedded"):
                    verify(root)
                (dest / "model.json").write_bytes(original.read_bytes())
                verify(root)
                for rel in ("provider/live.py", "provider/d_audio_access.py"):
                    with self.subTest(rel=rel):
                        (dest / rel).write_bytes(b"edit")
                        with self.assertRaisesRegex(ValueError, "stale process provider"):
                            verify(root)
                        (dest / rel).write_bytes(b"test")
                (dest.parent / "Removed.dengine").mkdir()
                with self.assertRaisesRegex(ValueError, "detached engine"):
                    verify(root)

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
                (contents / "MacOS/App").write_text(" ".join(sorted(SCOPE["EXTENSION_PROGRAMS"])))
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
