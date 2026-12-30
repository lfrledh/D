"""Audit the exact build check using private, tiny declarations only."""
import copy
import json
from pathlib import Path
import runpy
import subprocess
import tempfile
import unittest
import uuid

GATE = runpy.run_path(str(Path(__file__).resolve().parents[1] / "check-engine-catalog.py"))



class TrialRegistrationTests(unittest.TestCase):
    def test_qa_only_sees_eligible_native_factories(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            engines = []
            for name in ["Open", "Other"]:
                directory = root / "Engines" / name / "Sources"
                directory.mkdir(parents=True)
                (directory / (name + "Deployment.swift")).write_text(
                    "extension " + name + "Factory: EngineFactory {\n}")
                engines.append(dict(id=name, mode="native", developmentOnly=True))
            model = dict(engine={"id": "Open"}, extensionTrial=True, offered=False, preparation=[])
            def project(record):
                return GATE["factory_source"](root, dict(engines=engines, models=[record]))
            generated = project(model)
            self.assertIn("#elseif D_EXTENSION_QA\nimport DAdapterOpen\n#endif", generated)
            self.assertIn("#elseif D_EXTENSION_QA\n        factories += [\n        OpenFactory.self,\n        ]", generated)
            for invalid in (dict(offered=True), dict(commandOnly=True), dict(preparation=[{}]),
                            dict(extensionTrial=False)):
                with self.assertRaisesRegex(ValueError, "trial"):
                    project({**model, **invalid})
            engines[0]["developmentOnly"] = False
            with self.assertRaisesRegex(ValueError, "trial"):
                project(model)
            pair = [dict(model, id="alternate"), dict(engine={"id":"Open"}, id="regular", offered=True)]
            joint = GATE["factory_source"](root, dict(engines=engines, models=pair))
            self.assertEqual(joint.count("OpenFactory.self"), 1)
            self.assertEqual(joint.count("import DAdapterOpen"), 1)
            engines[0]["developmentOnly"] = True
            engines[0]["mode"] = "subprocess"
            with self.assertRaisesRegex(ValueError, "trial"):
                project(model)


class ProcessBindingTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.entry = dict(id="audio.test", version=1, mode="subprocess", tasks=["speech.generate"],
                          converters={}, developmentOnly=True)
        self.model = dict(engine=dict(id=self.entry["id"], config={"limit": 256}), tasks=[{"task": "speech.generate"}],
                          residency=["full"], preparation=[], memory=dict(baseBytes=32, workspaceBytes=64),
                          files=[dict(size=12), dict(size=20)])
        self.model["tasks"][0].update(inputs={"text": {"required": True}},
                                      output=dict(format="audio/wav", sampleRate=24000, channels=1))
        self.directory = self.root / "Engines" / self.entry["id"]
        self.directory.mkdir(parents=True)
        self.recipe = dict(factory="ExampleProcess", kind="speech", script="provider/entry.py",
                           dependencies=["provider/sub/core.py"], input={"text": True},
                           configuration={"limit": 256}, workspaceBytes=64)
        self.target = self.directory / "Sources" / "ExampleProcessDeployment.swift"

    def bind(self, generate=False):
        (self.directory / "process.json").write_text(json.dumps(self.recipe))
        catalog = dict(engines=[self.entry], models=[self.model])
        GATE["bind_processes"](self.root, catalog, generate)
        return GATE["factory_source"](self.root, catalog)

    def test_process_needs_no_handwritten_swift(self):
        with self.assertRaises(ValueError):
            self.bind()
        index = self.bind(True)
        self.assertIn("#if DEBUG\nimport DAdapterExampleProcess", index)
        self.assertIn("SignedAudioProcess.install", self.target.read_text())
        self.assertEqual(self.bind(), index)
        self.target.write_text("handwritten")
        with self.assertRaises(ValueError):
            self.bind(True)
        self.assertEqual(self.target.read_text(), "handwritten")

    def test_refuses_unsafe_or_ambiguous_deployments(self):
        for change in [dict(script="provider/../escape.py"), dict(dependencies=["provider/Entry.py"]),
                       dict(factory='Example"}'), dict(workspaceBytes=True), dict(configuration={"limit": 255})]:
            previous = self.recipe
            self.recipe = dict(previous, **change)
            with self.assertRaises(ValueError):
                self.bind(True)
            self.recipe = previous
        self.target.parent.symlink_to(self.root)
        with self.assertRaises(ValueError):
            self.bind(True)
        self.assertFalse(self.target.exists())

    def test_shipping_recipe_is_not_implicitly_a_trial(self):
        self.entry.pop("developmentOnly")
        self.model.update(id="wave", offered=True, commandLine=False)
        self.bind(True)
        catalog = dict(engines=[self.entry], models=[self.model])
        self.assertEqual(GATE["trial_processes"](self.root, catalog), {})
        shipping = GATE["shipping_processes"](self.root, catalog)
        self.assertEqual(shipping, {"ExampleProcess.dengine": (self.entry["id"], self.recipe, "wave")})
        self.assertNotIn("D_EXTENSION_QA", self.target.read_text())
        self.assertEqual(GATE["shipping_processes"](self.root, dict(engines=[], models=[])), {})
        for change in (dict(extensionTrial=True), dict(offered=False), dict(commandOnly=True)):
            with self.assertRaises(ValueError):
                GATE["shipping_processes"](self.root, dict(engines=[self.entry], models=[dict(self.model, **change)]))
        with self.assertRaises(ValueError):
            GATE["shipping_processes"](self.root, dict(engines=[self.entry], models=[self.model, self.model]))

    def test_process_pins_source_bytes_configuration_and_task(self):
        for change in [dict(preparation=[{}]), dict(files=[dict(size=16)]), dict(residency=["layered"]),
                       dict(tasks=[{"task": "music.generate"}])]:
            previous = self.model
            self.model = dict(previous, **change)
            with self.assertRaises(ValueError):
                self.bind(True)
            self.model = previous
        self.assertFalse(self.target.exists())

    def test_rejects_inconsistent_media_contract_before_generation(self):
        task = self.model["tasks"][0]
        for changes in (dict(inputs={"prompt": {"required": True}}), dict(inputs={"text": {"required": False}}),
                        dict(inputs={"text": {"required": 1}}),
                        *(dict(output=dict(task["output"], **v)) for v in
                          ({"format": "video/mp4"}, {"sampleRate": 0}, {"channels": True}, {"channels": 3}))):
            with self.subTest(changes=changes), self.assertRaises(ValueError):
                self.model["tasks"] = [dict(task, **changes)]
                self.bind(True)
        self.assertFalse(self.target.exists())

    def test_audio_condition_bounds_are_not_ignored(self):
        self.entry["tasks"] = ["music.generate"]
        self.model["tasks"] = [dict(task="music.generate",
                                    inputs={k: {"required": True} for k in ("prompt", "sourceAudio")},
                                    output=dict(format="audio/wav", sampleRate=48000, channels=2))]
        self.model["tasks"][0]["parameters"] = [dict(id="mode", type="text", oneOf=["a", "b"])]
        self.model["engine"]["config"] = self.recipe["configuration"] = dict(maxSourceSeconds=10)
        self.recipe["input"] = dict(maxPromptBytes=128, maxSeconds=10, allowed={"mode": ["a", "b"]})
        self.bind(True)
        self.assertIn('maximumBytes: 128, seconds: 10, allowed: ["mode": ["a", "b"]]', self.target.read_text())
        self.recipe["input"]["allowed"]["mode"] = ["a"]
        with self.assertRaises(ValueError):
            self.bind(True)
        self.recipe["input"]["allowed"]["mode"].append("b")
        self.recipe["input"]["maxSeconds"] = 11
        with self.assertRaises(ValueError):
            self.bind()
        self.recipe["input"]["maxSeconds"] = 0
        with self.assertRaises(ValueError):
            self.bind(True)


class EngineCatalogTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.temp = tempfile.TemporaryDirectory()
        cls.addClassCleanup(cls.temp.cleanup)
        cls.base = Path(cls.temp.name)
        cls.compiler = cls.base / "catalog-check"
        GATE["compile_check"](cls.compiler)

    def setUp(self):
        root = self.base / uuid.uuid4().hex
        self.root = root
        for locale in ("en", "zh-Hans"):
            loc = root / "Packages/UI/Sources/UI/Resources/Localization" / (locale + ".json")
            loc.parent.mkdir(parents=True, exist_ok=True)
            loc.write_text('{"strings":{"help":"description"}}')
        model = root / "Models" / uuid.uuid4().hex
        engine = root / "Engines" / uuid.uuid4().hex
        for folder in (model, engine):
            folder.mkdir(parents=True)
        (engine / "engine.json").write_text(json.dumps({
            "id": engine.name, "version": 1, "mode": "native", "tasks": ["image.generate"], "converters": {}
        }))
        for name in ("SOURCE", "LICENSE"):
            (model / name).write_text("fixture")
        self.manifest = model / "model.json"
        self.manifest.write_text(json.dumps({
            "id": model.name, "repository": "local", "revision": "b" * 40,
            "files": [{"path": "weights", "size": 3, "sha256": "c" * 64}],
            "display": {"family": "probe", "name": "fixture", "precision": "test", "purposeKey": "help"},
            "engine": {"id": engine.name, "minVersion": 1, "config": {}},
            "tasks": [{"task": "image.generate", "inputs": {"prompt": {"required": True}},
                       "parameters": [{"type": "integer", "group": "basic", "id": "steps", "default": 4,
                                       "multipleOf": 2, "helpKey": "help"}], "output": {"format": "png"}}],
            "verification": ["fixture"], "memory": {"fixed": 44}, "residency": ["full"],
            "preparation": [], "offered": True
        }))

    def test_compiler_and_index_must_use_the_same_implementation(self):
        package = self.root / "Backends/MLX"
        package.mkdir(parents=True)
        (self.root / "Engines/_host/Registry").mkdir(parents=True)
        (package / "EnginePackages").symlink_to("../../Engines")
        (package / "Registry").symlink_to("../../Engines/_host/Registry")
        GATE["verify_compilation_roots"](self.root)
        (package / "EnginePackages").unlink()
        (package / "EnginePackages").symlink_to("../../Models")
        with self.assertRaisesRegex(ValueError, "incorrect engine compilation root"):
            GATE["verify_compilation_roots"](self.root)

    def test_factory_from_source_tree_only(self):
        catalog = GATE["collect"](self.root)["catalog"]
        generate = GATE["factory_source"]
        with self.assertRaisesRegex(ValueError, "missing compiled factory"):
            generate(self.root, catalog)
        sources = self.root / "Engines" / catalog["engines"][0]["id"] / "Sources"
        sources.mkdir()
        entry = sources / "ProbeDeployment.swift"
        entry.write_text("extension Probe: EngineFactory {\n}\n")
        self.assertIn("Probe.self,", generate(self.root, catalog))
        with self.assertRaisesRegex(ValueError, "ambiguous factory"):
            generate(self.root, {"engines": catalog["engines"] * 2})
        other = sources.with_name("Moved")
        sources.rename(other)
        sources.symlink_to(other)
        with self.assertRaisesRegex(ValueError, "linked entry point"):
            generate(self.root, catalog)

    def test_user_opened_credit_is_optional_strict_and_https_only(self):
        payload = GATE["collect"](self.root)
        display = payload["catalog"]["models"][0]["display"]
        GATE["validate"](payload, self.compiler)
        credit = dict(text="Studio", url="https://example.org")
        display["attribution"] = credit
        GATE["validate"](payload, self.compiler)
        for bad in [dict(text=""), dict(text=" "), dict(text="A\nB"), dict(text="A" * 129),
                    dict(url="https://"), dict(url="http://example.org"), dict(url="file:///tmp/data"),
                    dict(url="https://a:b@example.org"), dict(url="https://example.org/path with space"),
                    dict(url="https://example.org/" + "x" * 1024), dict(other=True)]:
            with self.subTest(bad=bad):
                display["attribution"] = {**credit, **bad}
                self.reject(payload)
        display["attribution"] = dict(text="Studio")
        self.reject(payload)

    def test_tensor_layout_bound_to_engine_and_files_before_packaging(self):
        payload = GATE["collect"](GATE["ROOT"])
        rows = [row for row in payload["catalog"]["models"] if row.get("tensorLayout")]
        self.assertTrue(rows)
        GATE["validate"](payload, self.compiler)
        for row in rows:
            current = row.pop("tensorLayout")
            self.reject(payload)
            row["tensorLayout"] = current
            for changes in [dict(width=0), dict(layers=-1),
                            dict(vaeType="F16"), dict(packed8=not current["packed8"]),
                            dict(textShards=current["textShards"] + 1)]:
                row["tensorLayout"] = dict(current, **changes)
                self.reject(payload)
            row["tensorLayout"] = dict(current, textShards=current["diffusionShards"],
                                         diffusionShards=current["textShards"])
            self.reject(payload)
            row["tensorLayout"] = current
            for f in row["files"]:
                if f["path"].endswith(("config.json", ".index.json", "quantization.json")):
                    name = f["path"]
                    if name.startswith(("vae/", "transformer/", "text_encoder/")) or name == "quantization.json":
                        if not name.endswith("generation_config.json"):
                            f["path"] = name + ".other"
                            self.reject(payload)
                            f["path"] = name

    def test_real_validator_not_just_json(self):
        payload = GATE["collect"](self.root)
        GATE["validate"](payload, self.compiler)
        for field, bad in (("multipleOf", 3), ("multipelOf", 3), ("helpKey", "unknown"), ("type", "executable")):
            edited = copy.deepcopy(payload)
            edited["catalog"]["models"][0]["tasks"][0]["parameters"][0][field] = bad
            self.reject(edited)
        for key, value in (("engines", []), ("models", 1)):
            edited = copy.deepcopy(payload)
            edited["catalog"][key] = value
            self.reject(edited)
        payload["catalog"]["engines"][0]["tasks"] = ["music.generate"]
        self.reject(payload)

    def test_variants_of_one_revision_need_distinct_workflow_identities(self):
        data = GATE["collect"](self.root)
        models = data["catalog"]["models"]
        variant = copy.deepcopy(models[0])
        variant["id"] += "-sibling"
        models.append(variant)
        self.reject(data)
        variant["workflowNamespace"] = variant["id"]
        GATE["validate"](data, self.compiler)
        variant["workflowNamespace"] = "other"
        self.reject(data)

    def test_disclosure_uses_localized_facts_and_public_links(self):
        data = GATE["collect"](self.root)
        data["keys"] += ["modelAcquisition.scope.weights"]
        source = dict(url="https://example.org/LICENSE", evidence="fixedLicenseText")
        component = dict(id="publication", scopes=["weights"], sources=[source])
        data["catalog"]["models"][0]["acquisitionDisclosure"] = dict(
            version=2, checkedAt="2026-12-28",  access="unverified", components=[component])
        GATE["validate"](data, self.compiler)
        for target, key, value in ((component, "scopes", ["missing"]), (source, "evidence", ""),
                                   (source, "url", "file:///test"), (source, "url", "https://user@example.org")):
            original = target[key]
            target[key] = value
            self.reject(data)
            target[key] = original

    def test_digest_must_match_algorithm(self):
        payload = GATE["collect"](self.root)
        file = payload["catalog"]["models"][0]["files"][0]
        file["digestAlgorithm"] = "gitBlobSHA1"
        self.reject(payload)
        file["sha256"] = "f" * 40
        GATE["validate"](payload, self.compiler)
        del file["digestAlgorithm"]
        self.reject(payload)

    def reject(self, payload):
        result = subprocess.run([str(self.compiler)], input=json.dumps(payload).encode(), capture_output=True)
        self.assertEqual(result.returncode, 1)
        self.assertIn(b"Invalid declaration", result.stderr)

    def test_duplicate_keys_and_missing_material(self):
        self.manifest.write_text('{"id":1,"id":2}')
        with self.assertRaisesRegex(ValueError, 'duplicate key'):
            GATE["collect"](self.root)
        self.manifest.write_text(json.dumps({"id": self.manifest.parent.name}))
        (self.manifest.parent / "LICENSE").unlink()
        with self.assertRaisesRegex(ValueError, 'missing LICENSE'):
            GATE["collect"](self.root)
