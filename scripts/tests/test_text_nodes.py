"""Negative and extension cases for the bundled text-node compiler. No model downloads."""
import hashlib
import json
import os
import runpy
import shutil
import subprocess
import sys
import tempfile
import unittest
from copy import deepcopy
from itertools import count
from pathlib import Path
from unittest.mock import patch

TOOLS = runpy.run_path(str(Path(__file__).resolve().parents[1] / "generate-text-nodes.py"))
ROOT, RES, CATALOG = (TOOLS[k] for k in ("ROOT", "RESOURCES", "CATALOG"))
generate = TOOLS["generate"]
LANG = Path("Packages/UI/Sources/UI/Resources/Localization")


def write(file, value):
    file.write_text(json.dumps(value, ensure_ascii=False, indent=2) + "\n")


def read(file):
    return json.loads(file.read_bytes())


def digest(data):
    return hashlib.sha256(data).hexdigest()


def revised(obj, old, new):
    return json.loads(json.dumps(obj).replace(old, new))


def entries(output):
    return json.loads(output[CATALOG])["entries"]


class ReviewedCatalog:
    """Exercise the real CLI against a disposable, fully reviewed control."""

    def __init__(self, case, *, added=None):
        self.case = case
        self.root = case.root
        self.catalog = self.root / CATALOG
        self.history = case.nodes / "published-recipes.json"
        self.stamp = self.catalog.with_suffix(".sha256")
        self.script = self.root / "scripts/generate-text-nodes.py"
        self.script.parent.mkdir(exist_ok=True)
        shutil.copyfile(ROOT / self.script.relative_to(self.root), self.script)
        self.added = added
        self.releases = read(self.history)
        self.releases["releases"].append(dict(source="r51-fixture", added={}))
        self.accept()

    def accept(self):
        self.repin()
        self.control = generate(self.root, require_review=True)
        self.case.assertEqual(self.control[CATALOG].encode(), self.catalog.read_bytes())
        self.cli("--write")
        self.cli("--review")
        for path, text in self.control.items():
            self.case.assertEqual((self.root / path).read_bytes(), text.encode())

    def repin(self):
        # Recompute from the temporary inputs, including a mutated declaration.
        history = deepcopy(self.releases)
        release = history["releases"][-1]
        if self.added:
            entry = next(e for e in read(self.catalog)["entries"] if e["id"] == self.added)
            module = read(self.root / entry["provenance"])
            release["added"][self.added] = TOOLS["module_registration_digest"](entry, module)
        sha = digest(self.catalog.read_bytes())
        release["catalogSHA256"] = sha
        write(self.history, history)
        self.stamp.write_text(sha + "\n")

    def cli(self, flag, error=None):
        result = subprocess.run([sys.executable, "-B", str(self.script), flag], cwd=self.root,
                                capture_output=True, text=True, timeout=30)
        if error is None:
            self.case.assertEqual(result.returncode, 0, result.stderr)
        else:
            self.case.assertGreater(result.returncode, 0, result.stderr)
            self.case.assertNotIn("Traceback", result.stderr)
            self.case.assertIn(str(error), result.stderr)

    def reject(self, path, keys, value, reason):
        """Change exactly one JSON field, then restore and review the same bytes."""
        case = self.case
        saved = path.read_bytes()
        doc = json.loads(saved)
        obj = doc
        for key in keys[:-1]:
            obj = obj[key]
        case.assertNotEqual(obj.get(keys[-1]), value)
        obj[keys[-1]] = value
        try:
            write(path, doc)
            self.repin()
            paths = {self.root / name for name in self.control} | {path, self.history, self.stamp}
            before = {p: p.read_bytes() for p in paths}
            with case.assertRaisesRegex(ValueError, reason) as caught:
                generate(self.root, require_review=True)
            case.assertNotRegex(str(caught.exception),
                                "unreviewed model registrations|release digest requires review|"
                                "published model recipe changed|stale generated")
            for flag in ("--review", "--write"):
                self.cli(flag, caught.exception)
                case.assertEqual(before, {p: p.read_bytes() for p in paths})
        finally:
            path.write_bytes(saved)
            self.repin()
        case.assertEqual(generate(self.root, require_review=True), self.control)
        self.cli("--review")


class TextNodes(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(dir=os.environ.get("D_TEST_TEMP_DIR") or None)
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.nodes = self.root / "ModelNodes/Text"
        # Include node-local evidence, implementation descriptors and review history.
        shutil.copytree(ROOT / "ModelNodes", self.root / "ModelNodes")
        files = {RES / read(p)["manifest"] for p in self.nodes.glob("*/node.json")}
        files.update(p.relative_to(ROOT) for p in (ROOT / "Engines").glob("*/engine.json"))
        for entry in read(ROOT / CATALOG)["entries"]:
            if (entry.get("workflowIdentity") or "").startswith("image:"):
                path = Path(entry["provenance"])
                files.add(path)
        files.update(p.relative_to(ROOT) for p in
                     (ROOT / TOOLS["BACKEND"].parent / "Resources").glob("flux2-*-model.json"))
        for path in [CATALOG, LANG / "en.json", LANG / "zh-Hans.json", *sorted(files)]:
            self.assertFalse(path.is_absolute() or ".." in path.parts, path)
            (self.root / path.parent).mkdir(exist_ok=True, parents=True)
            shutil.copyfile(ROOT / path, self.root / path)
        self.file = self.nodes / "qwen35-9b-q4/node.json"
        self.node = json.loads(self.file.read_bytes())

    def fresh_id(self, stem):
        used = {e["id"].casefold() for e in read(self.root / CATALOG)["entries"]}
        used.update(read(p)["id"].casefold() for p in self.nodes.glob("*/node.json"))
        for i in count():
            name = stem if i == 0 else f"{stem}-{i}"
            if name.casefold() not in used and not any(p.exists() for p in (
                    self.nodes / name, self.root / "ModelNodes/Image" / name,
                    self.root / RES / (name + ".json"),
                    self.root / TOOLS["BACKEND"].parent / "Resources" / f"flux2-{name}-model.json")):
                return name

    def fresh_revision(self, name):
        used = {e["revision"] for e in read(self.root / CATALOG)["entries"]}
        used.update(read(self.root / RES / read(p)["manifest"])["revision"]
                    for p in self.nodes.glob("*/node.json"))
        for i in count():
            revision = digest(f"{name}-{i}".encode())[:40]
            if revision not in used:
                return revision

    def copy_labels(self, source, ident, *, fallback_spec=None):
        for lang in ("en", "zh-Hans"):
            path = self.root / LANG / (lang + ".json")
            data = read(path)
            for suffix in (".spec", ".memory"):
                prefix = "modelManagement.catalog."
                key = prefix + source + suffix
                if suffix == ".spec" and key not in data["strings"] and fallback_spec:
                    data["strings"][prefix + ident + suffix] = fallback_spec
                else:
                    data["strings"][prefix + ident + suffix] = data["strings"][key]
            write(path, data)

    def new_text(self, source_id, stem, *, repository=None):
        ident = self.fresh_id(stem)
        node = read(self.nodes / source_id / "node.json")
        manifest = read(self.root / RES / node["manifest"])
        revision = self.fresh_revision(ident)
        repo = repository or manifest["repository"]
        node, manifest = revised([node, manifest], manifest["repository"], repo)
        node, manifest = revised([node, manifest], manifest["revision"], revision)
        profiles = [read(p)["profileIndex"] for p in self.nodes.glob("*/node.json")]
        node.update(id=ident, profileIndex=max(profiles) + 1, catalogIndex=len(entries(generate(self.root))),
                    manifest=ident + ".json", previouslyVerified=False, offered=True)
        manifest["directoryName"] = ident
        (self.nodes / ident).mkdir()
        self.copy_labels(source_id, ident, fallback_spec=node["title"])
        return node, manifest

    def save_text(self, node, manifest):
        path = self.root / RES / node["manifest"]
        write(path, manifest)
        node["manifestSHA256"] = digest(path.read_bytes())
        write(self.nodes / node["id"] / "node.json", node)

    def assert_appended(self, before, output):
        self.assertEqual(output, generate(self.root))
        current, previous = entries(output), entries(before)
        self.assertEqual(len(current), len(previous) + 1)
        self.assertEqual(current[:-1], previous)

    def test_only_reviewed_indexes_are_neutral(self):
        ReviewedCatalog(self)
        gate = runpy.run_path(str(ROOT / "scripts/check-model-neutral.py"))
        for part in gate["PUBLIC"]:
            (self.root / part).mkdir(parents=True, exist_ok=True)
        copy = self.root / "D" / TOOLS["INDEX"].name
        copy.write_bytes((self.root / TOOLS["INDEX"]).read_bytes())
        for hits in gate["reviewed_scans"](self.root):
            paths = {path for path, _, _ in hits}
            self.assertIn(copy.relative_to(self.root).as_posix(), paths)
            for key in ("INDEX", "BACKEND"):
                self.assertNotIn(TOOLS[key].as_posix(), paths)
        for key in ("INDEX", "BACKEND"):
            p = self.root / TOOLS[key]
            raw = p.read_bytes()
            for bad in (raw + b"func hidden() {}\n", raw.replace(b"//", b"/*", 1)):
                p.write_bytes(bad)
                with self.assertRaisesRegex(ValueError, "Stale or linked"):
                    gate["reviewed_scans"](self.root)
            p.unlink()
            p.symlink_to(copy)
            with self.assertRaises(ValueError):
                gate["reviewed_scans"](self.root)
            p.unlink()
            p.write_bytes(raw)

    def test_r3_observations_have_explicit_outcomes(self):
        # R3 first, freeze and append. Persist the intermediate catalog and pin
        # so the next generation actually checks the newly recorded identity.
        before = generate(self.root)
        node, manifest = self.new_text("qwen25-0.5b-q4", "audit-extension")
        first = self.register_text_revision(before, node, manifest)
        baseline = self.nodes / "compatibility-725fcff.json"
        frozen = read(baseline)
        frozen["identities"][node["id"]] = TOOLS["recipe_digest"](entries(first)[-1])
        original = baseline.read_bytes()
        write(baseline, frozen)
        with patch.dict(generate.__globals__, FROZEN_DIGEST=digest(baseline.read_bytes())):
            result = generate(self.root)
            self.assertEqual(result[TOOLS["INDEX"]].count(f'profile: .init(id: "{manifest["repository"]}",'), 1)
        baseline.write_bytes(original)
        second, extra = self.new_text(node["id"], "audit-next")
        self.register_text_revision(first, second, extra)

    def register_text_revision(self, before, node, manifest):
        weight = next(f for f in manifest["files"] if f["name"].endswith(".safetensors"))
        weight["checksum"] = digest(manifest["revision"].encode())
        self.save_text(node, manifest)
        result = generate(self.root)
        self.assert_appended(before, result)
        self.assertIn(f'id: "{manifest["repository"]}@{manifest["revision"]}"', result[TOOLS["INDEX"]])
        catalog = self.root / CATALOG
        catalog.write_bytes(result[CATALOG].encode())
        catalog.with_suffix(".sha256").write_text(digest(catalog.read_bytes()) + "\n")
        return result

    def test_r3_reject_rehashed_text_revisions(self):
        for case, reason in (("duplicate", "duplicate manifest"), ("replace", "existing catalog identity changed"),
                             ("processor", "visual processor class"), ("context", "max_position_embeddings"),
                             ("scale", "parameter scale mismatch"), ("validation", "previouslyVerified")):
            with self.subTest(case=case):
                # Each mutation starts with an independent, valid catalog.
                fixture = TextNodes()
                try:
                    fixture.setUp()
                    fixture.mutate_r3_text(case)
                    with self.assertRaisesRegex(ValueError, reason):
                        generate(fixture.root)
                finally:
                    fixture.doCleanups()

    def mutate_r3_text(self, case):
        before = generate(self.root)
        if case == "validation":
            path = self.nodes / "qwen25-1.5b-q4/node.json"
            node = read(path)
            self.assertIs(node["previouslyVerified"], False)
            write(path, dict(node, previouslyVerified=True))
            return
        source = "qwen35-9b-q4" if case == "processor" else "qwen25-0.5b-q4"
        node, manifest = self.new_text(source, "audit-extension")
        weight = next(f for f in manifest["files"] if f["name"].endswith(".safetensors"))
        prior = weight["checksum"]
        self.register_text_revision(before, node, manifest)
        if case == "duplicate":
            weight["checksum"] = prior
        elif case == "replace":
            revision = self.fresh_revision("replacement")
            node = revised(node, manifest["revision"], revision)
            manifest = revised(manifest, manifest["revision"], revision)
            next(f for f in manifest["files"] if f["name"].endswith(".safetensors"))["checksum"] = digest(revision.encode())
        else:
            if case == "processor":
                name, data = "preprocessor_config.json", b"{}"
            else:
                config = dict(model_type="qwen2", hidden_size=896, num_hidden_layers=24, num_attention_heads=14,
                              num_key_value_heads=2, vocab_size=151936, intermediate_size=4864,
                              quantization=dict(bits=4, group_size=64),
                              max_position_embeddings=1 if case == "context" else 32768)
                if case == "scale":
                    node.update(sizeTag="72B", title="Qwen 72B · 4-bit", displayTitle="Qwen 72B · 4-bit")
                    node["scale"]["billions"] = "72"
                name, data = "config.json", json.dumps(config).encode()
            item = next(f for f in manifest["files"] if f["name"] == name)
            item.update(algorithm="sha256", size=len(data), checksum=digest(data))
            (self.nodes / node["id"] / name).write_bytes(data)
        self.save_text(node, manifest)

    def test_r3_processor_and_scale_positive_controls(self):
        processor = dict(processor_class="Qwen3VLProcessor", patch_size=16,
                         merge_size=2, temporal_patch_size=2,
                         image_mean=[0.5]*3, image_std=[0.5]*3,
                         size=dict(shortest_edge=65536, longest_edge=16777216))
        validate = TOOLS["validate_processor"]
        validate(processor)
        for bad in (dict(min_pixels=1), dict(merge_size=True),
                    dict(image_std=[1, 1, 0]), dict(size={})):
            with self.subTest(bad=bad), self.assertRaisesRegex(ValueError, "processor"):
                validate(dict(processor, **bad))
        for d, h, k, layers, width, vocab, tied, amount, tag in (
                (896, 14, 2, 24, 4864, 151936, True, "0.49", "0.5B"),
                (8192, 64, 8, 80, 29568, 152064, False, "72", "72B")):
            TOOLS["validate_qwen2_scale"](
                dict(scale=dict(scope="total", billions=amount), sizeTag=tag),
                dict(hidden_size=d, num_attention_heads=h, num_key_value_heads=k,
                     num_hidden_layers=layers, intermediate_size=width,
                     vocab_size=vocab, tie_word_embeddings=tied))

    def test_new_configuration_must_match_inventory_before_generation(self):
        validate = TOOLS["validate_new_config"]
        node = dict(self.node, factory="qwen2", bits=4)
        files = {"config.json": {"size": 512}}
        quant = dict(bits=4, group_size=64)
        config = dict(model_type="qwen2", quantization=quant)
        with self.assertRaisesRegex(ValueError, "hidden_size"):
            validate(node, config, files)
        config.update(hidden_size=896, num_hidden_layers=24, num_attention_heads=14,
                      num_key_value_heads=2, vocab_size=151936, max_position_embeddings=32768,
                      intermediate_size=4864)
        validate(node, config, files)
        bf16 = dict(node, bits=0)
        unquantized = {k:v for k,v in config.items() if k != "quantization"}
        validate(bf16, unquantized, files)
        with self.assertRaisesRegex(ValueError, "quantization"):
            validate(bf16, dict(unquantized, quantization=None), files)
        for key in ("num_key_value_heads", "vocab_size", "num_hidden_layers", "intermediate_size"):
            with self.subTest(key=key), self.assertRaisesRegex(ValueError, key):
                validate(node, dict(config, **{key: True}), files)
        for bad in (dict(rope_theta=0), dict(rope_scaling=dict(type="dynamic", factor=2))):
            with self.subTest(bad=bad), self.assertRaisesRegex(ValueError, "rope"):
                validate(node, dict(config, **bad), files)
        with self.assertRaisesRegex(ValueError, "disagrees"):
            validate(node, dict(config, quantization_config=dict(quant, bits=8)), files)

    def test_null_disagreement_and_incomplete_vlm_are_not_runtime_contracts(self):
        d = self.node["acquisitionDisclosure"]
        item = next(c for c in d["components"] if c["id"] == "readme-disagreement")
        for bad in (None, False):
            item["sources"] = bad
            write(self.file, self.node)
            with self.subTest(sources=bad), self.assertRaisesRegex(ValueError, "invalid disagreement"):
                generate(self.root)
        config = dict(model_type="qwen3_5", architectures=["Qwen3_5ForConditionalGeneration"],
                      text_config=dict(model_type="qwen3_5_text", hidden_size=4096, num_hidden_layers=32,
                                       dtype="bfloat16"),
                      vision_config=dict(model_type="qwen3_5", out_hidden_size=5120),
                      quantization=dict(group_size=64, bits=4))
        validate = TOOLS["validate_new_config"]
        with self.assertRaisesRegex(ValueError, "max_position_embeddings"):
            validate(self.node, config, {})
        config["text_config"]["max_position_embeddings"] = 262144
        with self.assertRaisesRegex(ValueError, "out_hidden_size"):
            validate(self.node, config, {})

    def test_source_types_and_wrong_evidence_fail_before_catalog_generation(self):
        for field in ("checkedAt", "license", "sha256"):
            node = json.loads(json.dumps(self.node))
            d = node["acquisitionDisclosure"]
            c = next(c for c in d["components"] if c["id"] == "weights")
            if field == "checkedAt":
                del d[field]
            elif field == "license":
                c[field] = True
            else:
                c["sources"][0][field] = "0" * 64
            write(self.file, node)
            with self.subTest(field=field), self.assertRaisesRegex(ValueError, field):
                generate(self.root)

    def test_public_numbers_are_complete_tokens(self):
        for field, old, bad in [("displayTitle", "9B", "19B"), ("displayTitle", "4-bit", "14-bit"),
                                ("modelSpec", "4-bit", "14-bit"), ("title", "Q4", "Q8")]:
            node = dict(self.node)
            node[field] = node[field].replace(old, bad)
            write(self.file, node)
            with self.subTest(field=field, bad=bad), self.assertRaisesRegex(ValueError, "precision|size label"):
                generate(self.root)

    def test_image_provenance_and_bilingual_materials(self):
        before = generate(self.root)
        catalog = json.loads(before[CATALOG])
        TOOLS["check_image_contracts"](self.root, catalog)
        original = next(e for e in catalog["entries"] if e["id"] == "flux2-klein-4b-bf16")
        ident = self.fresh_id("qa-bf16")
        revision = self.fresh_revision(ident)
        entry = revised(original, original["revision"], revision)
        entry["id"] = ident
        manifest = read(self.root / entry["provenance"])
        manifest["revision"] = revision
        # R3 image: change the weight in both inventories but leave the new
        # entry pointing at the old manifest. No locale entries exist yet.
        weight = next(f for f in manifest["files"] if f["path"].endswith(".safetensors"))
        prior = weight.get("digest", weight.get("sha256"))
        self.assertEqual(len(prior), 64)
        self.assertIn(prior, json.dumps(entry))
        checksum = digest(revision.encode())
        manifest = revised(manifest, prior, checksum)
        entry = revised(entry, prior, checksum)
        path = Path(entry["provenance"]).with_name(f"flux2-{ident}-model.json")
        write(self.root / path, manifest)
        catalog["entries"].append(entry)
        write(self.root / CATALOG, catalog)
        with self.assertRaisesRegex(ValueError, "image provenance mismatch"):
            generate(self.root)
        entry["provenance"] = str(path)
        write(self.root / CATALOG, catalog)
        for locale in ("zh-Hans", "en"):
            with self.assertRaisesRegex(ValueError, "image localization"):
                generate(self.root)
            file = self.root / LANG / (locale + ".json")
            lang = read(file)
            for key in ("memory", "spec"):
                prefix = "modelManagement.catalog."
                lang["strings"][prefix + ident + "." + key] = lang["strings"][prefix + original["id"] + "." + key]
            write(file, lang)
        with self.assertRaisesRegex(ValueError, "scale source date"):
            generate(self.root)
        manifest["scaleCheckedAt"] = "2026-12-19"
        write(self.root / path, manifest)
        result = generate(self.root)
        self.assert_appended(before, result)
        TOOLS["check_image_contracts"](self.root, json.loads(result[CATALOG]))
        def image_count(output):
            return sum((e.get("workflowIdentity") or "").startswith("image:") for e in entries(output))
        self.assertEqual(image_count(result), image_count(before) + 1)
        for projection in (TOOLS["INDEX"], TOOLS["BACKEND"], CATALOG):
            self.assertIn(manifest["revision"], result[projection])
        manifest["schemaVersion"] = True
        write(self.root / path, manifest)
        with self.assertRaisesRegex(ValueError, "image schema"):
            generate(self.root)

    def add_klein(self, kind="bf16", ident="qa-image", revision=None):
        catalog = read(self.root / CATALOG)
        source = next(e for e in catalog["entries"] if e["id"] == "flux2-klein-4b-" + kind)
        ident = self.fresh_id(ident)
        revision = revision or self.fresh_revision(ident)
        entry = revised(source, source["revision"], revision)
        manifest = revised(read(self.root / source["provenance"]), source["revision"], revision)
        entry["id"] = ident
        entry["provenance"] = str(Path(entry["provenance"]).with_name("flux2-" + ident + "-model.json"))
        manifest["scaleCheckedAt"] = "2024-02-29"
        catalog["entries"].append(entry)
        write(self.root / CATALOG, catalog)
        write(self.root / entry["provenance"], manifest)
        self.copy_labels(source["id"], ident)
        return catalog, entry, manifest

    def test_r4_q8extension_and_invalid_precision(self):
        original = generate(self.root)
        catalog, entry, manifest = self.add_klein("q8")
        output = generate(self.root)
        self.assert_appended(original, output)
        self.assertTrue(all(entry["revision"] in text for text in output.values()))
        for target, flag in ((TOOLS["INDEX"], "q8: true"), (TOOLS["BACKEND"], "true, true)")):
            line = next(line for line in output[target].splitlines() if entry["revision"] in line)
            self.assertIn(entry["id"], line)
            self.assertIn(flag, line)
        del entry["imageProfile"]
        write(self.root / CATALOG, catalog)
        with self.assertRaisesRegex(ValueError, "adapter contract"):
            generate(self.root)

    def add_study(self):
        # Synthetic, independently sourced CPU module. No inherited MLX profile,
        # license, source, precision, or localization from a released model.
        catalog = read(self.root / CATALOG)
        ident = self.fresh_id("local-study")
        revision = self.fresh_revision(ident)
        repository = "Example/Study"
        file = self.root / "ModelNodes/Image" / ident / "module.json"
        file.parent.mkdir(parents=True)
        payload = bytes(range(32))
        contents = [dict(path="parameters.bin", size=len(payload), digestAlgorithm="sha256", sha256=digest(payload))]
        summary = "modelAcquisition.summary." + ident
        component = "modelAcquisition.component." + ident
        source = dict(url=f"https://huggingface.co/{repository}/tree/{revision}", revision=revision,
                      evidence="unverified", sha256=None)
        disclosure = dict(version=2, checkedAt="2024-02-29",  access="publicRepository",
                          components=[dict(id="weights", scopes=["weights"], license=None,
                                           sources=[source])])
        entry = dict(id=ident, repository=repository, revision=revision, files=contents,
                     workflowIdentity="image:" + revision, workflowProfileID="d.image.generate",
                     title="Study · F32", preparation="none", provenance=str(file.relative_to(self.root)),
                     modelSpec="Study · F32 · CPU", memoryGuidance="Study · F32 · CPU，内存峰值未测。",
                     acquisitionDisclosure=disclosure)
        catalog["entries"].append(entry)
        write(self.root / CATALOG, catalog)
        for loc, memory, notice, weights in (
                ("en", "Study · F32 · CPU, peak memory unmeasured.",
                 "Study · F32 · License and commercial use unverified.",
                 "Study · F32 · Weight license unverified."),
                ("zh-Hans", entry["memoryGuidance"], "Study · F32 · 许可与商用资格未核实。",
                 "Study · F32 · 权重许可未核实。")):
            path = self.root / LANG / (loc + ".json")
            obj = read(path)
            obj["strings"].update({f"modelManagement.catalog.{ident}.memory": memory,
                                   f"modelManagement.catalog.{ident}.spec": entry["modelSpec"],
                                   summary: notice, component: weights})
            write(path, obj)
        spec = dict(backendID="org.study.cpu", version="1.0", recipe="linear-v1", device="CPU",
                    precision="F32", operationVersion=1, operation=entry["workflowProfileID"],
                    identity=entry["workflowIdentity"], offered=True,
                    filesSHA256=digest(json.dumps(contents, sort_keys=True, separators=(",", ":")).encode()))
        write(file, spec)
        return catalog, entry, spec

    def test_r51_image_backend_ids_and_access_after_review(self):
        _, entry, spec = self.add_study()
        reviewed = ReviewedCatalog(self, added=entry["id"])
        self.assertIn(spec["backendID"], reviewed.control[TOOLS["INDEX"]])
        for backend in sorted(TOOLS["RESERVED_BACKEND_IDS"].union(TOOLS["FACTORIES"])):
            with self.subTest(backend=backend):
                reviewed.reject(self.root / entry["provenance"], ("backendID",), backend,
                                "reserved backendID")
        for access in ("publicRepo", "invented"):
            with self.subTest(access=access):
                reviewed.reject(self.root / CATALOG, ("entries", -1, "acquisitionDisclosure", "access"),
                                access, "access")

    def test_r51_image_offered_belongs_only_to_the_module(self):
        _, entry, spec = self.add_study()
        self.assertNotIn("offered", entry)
        module = self.root / entry["provenance"]
        reviewed = ReviewedCatalog(self, added=entry["id"])
        outputs = {}
        for offered in (True, False):
            if not offered:
                write(module, dict(spec, offered=False))
                reviewed.accept()
            outputs[offered] = reviewed.control
            lines = [line for line in reviewed.control[TOOLS["INDEX"]].splitlines()
                     if entry["revision"] in line]
            self.assertEqual(len(lines), 1)
            self.assertIn("offered: " + str(offered).lower(), lines[0])
            for misplaced in (offered, not offered):
                with self.subTest(module=offered, catalog=misplaced):
                    reviewed.reject(self.root / CATALOG, ("entries", -1, "offered"), misplaced, "offered")
        self.assertEqual(outputs[True][CATALOG], outputs[False][CATALOG])
        self.assertEqual(outputs[True][TOOLS["BACKEND"]], outputs[False][TOOLS["BACKEND"]])

    def test_dev_supply_changes_both_routes_but_not_saved_identity(self):
        original = generate(self.root)
        path = self.root / TOOLS["BACKEND"].parent / "Resources/flux2-dev-model.json"
        manifest = read(path)
        for change in [dict(offered=None), dict(offered=1), dict(available=False)]:
            write(path, dict(manifest, **change))
            with self.assertRaisesRegex(ValueError, "invalid image availability|unknown Dev fields"):
                generate(self.root)
        write(path, dict(manifest, offered=False))
        withdrawn = generate(self.root)
        self.assertEqual(original[CATALOG], withdrawn[CATALOG])
        for target, symbol in [("INDEX", "FluxDevRegistration"), ("BACKEND", "GeneratedDevAvailability")]:
            key = TOOLS[target]
            before = original[key].split("enum " + symbol + " {", 1)[1].split("}", 1)[0]
            self.assertIn("let offered = true", before)
            self.assertEqual(original[key].replace(before, before.replace("= true", "= false")), withdrawn[key])

    def test_compiled_image_module_is_local_separate_and_pinned(self):
        before = generate(self.root)
        catalog, entry, spec = self.add_study()
        file = self.root / entry["provenance"]
        index = generate(self.root)
        self.assert_appended(before, index)
        self.assertIn("org.study.cpu", index[TOOLS["INDEX"]])
        self.assertNotIn(entry["revision"], index[TOOLS["BACKEND"]])
        self.check_image_mutations(json.loads(index[CATALOG]), entry["id"])
        repository = entry["repository"]
        for invalid in ["Example/..", "Example/测试", "./repo"]:
            entry["repository"] = invalid
            write(self.root / CATALOG, catalog)
            with self.assertRaisesRegex(ValueError, "module binding"):
                generate(self.root)
        entry["repository"] = repository
        write(self.root / CATALOG, catalog)
        for change, reason in [(dict(operationVersion=2), "module contract"),
                               (dict(operation="d.model.language"), "module contract"),
                               (dict(filesSHA256="f"*64), "module digest"),
                               (dict(identity="image:"+"b"*40), "module binding"),
                               (dict(backendID="../load"), "invalid backendID")]:
            write(file, dict(spec, **change))
            with self.subTest(change=change):
                with self.assertRaisesRegex(ValueError, reason) as error:
                    generate(self.root)
                self.assertIn(entry["id"], str(error.exception))

    def test_r4_q8offer_and_unavailable(self):
        baseline = generate(self.root)
        for kind in ["q8", "bf16"]:
            entry = next(e for e in json.loads(baseline[CATALOG])["entries"] if e["id"] == "flux2-klein-4b-" + kind)
            path = self.root / entry["provenance"]
            original = path.read_bytes()
            write(path, dict(json.loads(original), offered=False))
            out = generate(self.root, require_review=True)
            self.assertEqual(baseline[CATALOG], out[CATALOG])
            self.assertIn("offered: false", next(l for l in out[TOOLS["INDEX"]].splitlines() if entry["revision"] in l))
            self.assertIn(", false)", next(l for l in out[TOOLS["BACKEND"]].splitlines() if entry["revision"] in l))
            path.write_bytes(original)

    def test_r4_normal_then_freeze_replace_and_coexist(self):
        before = generate(self.root)
        catalog, entry, manifest = self.add_klein()
        out = generate(self.root)
        self.assert_appended(before, out)
        self.assertTrue(all(entry["revision"] in text for text in out.values()))
        with self.assertRaisesRegex(ValueError, "unreviewed model registrations"):
            generate(self.root, require_review=True)
        history = self.nodes / "published-recipes.json"
        frozen = json.loads(history.read_bytes())
        frozen["releases"].append({"source": "fixture-a", "added": {entry["id"]: TOOLS["registration_digest"](entry, {})}})
        write(history, frozen)
        self.assertEqual(generate(self.root, require_review=True), out)
        path = self.root / entry["provenance"]
        replacement = self.fresh_revision("qa-next")
        write(path, revised(manifest, entry["revision"], replacement))
        replaced = deepcopy(catalog)
        replaced["entries"][-1] = revised(entry, entry["revision"], replacement)
        write(self.root / CATALOG, replaced)
        stamp = (self.root / CATALOG).with_suffix(".sha256")
        stamp.write_text(hashlib.sha256((self.root / CATALOG).read_bytes()).hexdigest())
        with self.assertRaisesRegex(ValueError, "published model recipe"):
            generate(self.root)
        write(self.root / CATALOG, catalog)
        write(path, manifest)
        stamp.unlink()
        self.add_klein(ident="qa-next", revision=replacement)
        both = generate(self.root)
        self.assert_appended(out, both)
        self.assertEqual(len(entries(both)), len(entries(before)) + 2)
        for text in both.values():
            self.assertIn(entry["revision"], text)
            self.assertIn(replacement, text)

    def test_r4_label_and_localized_precision(self):
        catalog, entry, _ = self.add_klein()
        original = entry["title"]
        entry["title"] = "FLUX.2 Klein 99B · Q2"
        write(self.root / CATALOG, catalog)
        with self.assertRaisesRegex(ValueError, "size label"):
            generate(self.root)
        entry["title"] = original
        write(self.root / CATALOG, catalog)
        for lang in ("zh-Hans", "en"):
            path = self.root / LANG / (lang + ".json")
            saved = path.read_bytes()
            data = json.loads(saved)
            data["strings"][f'modelManagement.catalog.{entry["id"]}.spec'] = "Klein 4B Q2"
            write(path, data)
            with self.assertRaisesRegex(ValueError, "precision mismatch"):
                generate(self.root)
            path.write_bytes(saved)

    def test_r4_date_origin_and_small(self):
        catalog, entry, manifest = self.add_klein()
        generate(self.root)  # Leap day.
        path = self.root / entry["provenance"]
        for bad in ("2026-99-95", "2026-02-29"):
            write(path, dict(manifest, scaleCheckedAt=bad))
            with self.assertRaisesRegex(ValueError, "scale source date"):
                generate(self.root)
        write(path, manifest)
        source = next(e for e in catalog["entries"] if e["id"] == "flux2-klein-4b-bf16")
        own = entry["acquisitionDisclosure"]
        entry["acquisitionDisclosure"] = source["acquisitionDisclosure"]
        write(self.root / CATALOG, catalog)
        with self.assertRaisesRegex(ValueError, "source mismatch"):
            generate(self.root)
        entry["acquisitionDisclosure"] = own
        for length in [1, 9]:
            for obj in [manifest, entry]:
                next(f for f in obj["files"] if f["path"].endswith(".safetensors")).update(
                    size=length, sha256="abc1"*16)
            write(path, manifest)
            write(self.root / CATALOG, catalog)
            with self.assertRaisesRegex(ValueError, "invalid weight"):
                generate(self.root)

    def test_image_projections_use_every_backend_file_and_its_digest_algorithm(self):
        catalog = json.loads(generate(self.root)[CATALOG])
        TOOLS["check_image_contracts"](self.root, catalog)
        for entry in catalog["entries"]:
            if (entry.get("workflowIdentity") or "").startswith("image:"):
                self.check_image_mutations(catalog, entry["id"])

    def check_image_mutations(self, catalog, ident):
        index = next(i for i, e in enumerate(catalog["entries"]) if e["id"] == ident)
        original = catalog["entries"][index]
        module = original["provenance"].startswith("ModelNodes/Image/")
        file_error = "module digest" if module else "image file mismatch"
        operation_error = "module binding" if module else "image operation mismatch"

        def reject(change, reason, **fields):
            modified = list(catalog["entries"])
            modified[index] = dict(original, **fields)
            with self.subTest(entry=ident, change=change), self.assertRaisesRegex(ValueError, reason):
                TOOLS["check_image_contracts"](self.root, dict(catalog, entries=modified))

        files = original["files"]
        self.assertTrue(files)
        for i, item in enumerate(files):
            checksum = item["sha256"]
            other = "gitBlobSHA1" if item["digestAlgorithm"] == "sha256" else "sha256"
            for key, value in (("digestAlgorithm", other), ("size", item["size"] + 1),
                               ("sha256", ("0" if checksum[0] != "0" else "1") + checksum[1:])):
                changed = list(files)
                changed[i] = dict(item, **{key: value})
                reject((item["path"], key), file_error, files=changed)
        if len(files) > 1:
            reject("order", file_error, files=files[::-1])
        else:
            reject("filename", file_error, files=[dict(files[0], path="changed-" + files[0]["path"])])
        operation = "d.image.generate" if original["workflowProfileID"] == "d.image.flux2-dev" else "d.image.flux2-dev"
        reject("operation", operation_error, workflowProfileID=operation)

    def test_same_contract_extension_and_withdrawal(self):
        baseline = generate(self.root)
        for target, expected in baseline.items():
            self.assertEqual((ROOT / target).read_bytes(), expected.encode())
        node, source = self.new_text(self.node["id"], "extension", repository="example/extension")
        self.save_text(node, source)
        with self.assertRaisesRegex(ValueError, "duplicate manifest"):
            generate(self.root)
        weight = next(f for f in source["files"] if f["name"].endswith(".safetensors"))
        weight["checksum"] = digest(source["revision"].encode())
        self.save_text(node, source)
        result = generate(self.root)
        self.assert_appended(baseline, result)
        node["offered"] = False
        self.save_text(node, source)
        inactive = generate(self.root)
        self.assertEqual(inactive[CATALOG], result[CATALOG])
        self.assertEqual(inactive[TOOLS["BACKEND"]], result[TOOLS["BACKEND"]])
        self.assertIn(f'catalogID: "{node["id"]}", offered: false', inactive[TOOLS["INDEX"]])

    def test_audited_invalid_definitions_reject_even_after_repin(self):
        path = self.root / RES / self.node["manifest"]
        original = path.read_bytes()
        for case in ("reserved", "missing", "size/operation", "configuration mismatch",
                     "weights source", "frozen 725fcff", "total size", "duplicate file", "invalid access"):
            node = json.loads(json.dumps(self.node))
            manifest = json.loads(original)
            files = manifest["files"]
            if case == "reserved":
                files[0]["name"] = ".DOWNLOAD.LOCK"
                node["offered"] = False
            elif case == "missing":
                files.remove(next(f for f in files if f["name"].endswith(".safetensors")))
            elif case in ("size/operation", "configuration mismatch"):
                node["operation"] = "d.model.qwen38-27b"
                node["scale"]["billions"] = "27"
                if case == "configuration mismatch":
                    node.update(sizeTag="27B", title="27B · Q4", displayTitle="27B · 4-bit")
            elif case == "weights source":
                source = next(c for c in node["acquisitionDisclosure"]["components"] if c["id"] == "weights")
                source["sources"][0]["url"] = "https://example.org/unrelated"
            elif case == "frozen 725fcff":
                manifest["source"] = manifest["source"].replace(manifest["revision"], "c" * 40)
                manifest["revision"] = "c" * 40
                next(f for f in files if f["name"].endswith(".safetensors"))["checksum"] = "6" * 64
            elif case == "total size":
                files[0]["size"] = 2**63 - 1
            elif case == "duplicate file":
                files.append(dict(files[0], name=files[0]["name"].upper()))
            else:
                node["acquisitionDisclosure"]["access"] = "invented"
            write(path, manifest)
            node["manifestSHA256"] = hashlib.sha256(path.read_bytes()).hexdigest()
            write(self.file, node)
            with self.subTest(case=case), self.assertRaisesRegex(ValueError, node["id"] + ".*" + case):
                generate(self.root)

    def test_revision_coexistence_and_withdrawal(self):
        baseline = generate(self.root)
        for suffix in ("q4", "bf16"):
            path = self.nodes / f"qwen35-9b-{suffix}/node.json"
            write(path, dict(json.loads(path.read_bytes()), offered=False))
            inactive = generate(self.root)
            self.assertEqual(inactive[CATALOG], baseline[CATALOG])
            self.assertEqual(inactive[TOOLS["BACKEND"]], baseline[TOOLS["BACKEND"]])
            self.assertIn(f'catalogID: "qwen35-9b-{suffix}", offered: false', inactive[TOOLS["INDEX"]])

        source_id = "qwen25-0.5b-q4"
        old = read(self.root / RES / read(self.nodes / source_id / "node.json")["manifest"])["revision"]
        for same in (False, True):
            before = generate(self.root)
            node, extra = self.new_text(source_id, "sibling" if same else "stranger",
                                        repository=None if same else "example/stranger")
            repo, revision = extra["repository"], extra["revision"]
            weight = next(f for f in extra["files"] if f["name"].endswith(".safetensors"))
            weight["checksum"] = digest(revision.encode())
            self.save_text(node, extra)
            result = generate(self.root)
            self.assert_appended(before, result)
            self.assertIn(f'id: "{repo}@{revision}"', result[TOOLS["INDEX"]])
            self.assertIn(f'catalogID: "{node["id"]}", offered: true, factory: .qwen2', result[TOOLS["INDEX"]])
            self.assertIn("text:" + old, result[CATALOG])
            path = self.nodes / node["id"] / "node.json"
            write(path, dict(node, previouslyVerified=True))
            with self.assertRaisesRegex(ValueError, "previouslyVerified"):
                generate(self.root)
            write(path, node)

    def test_rejects_invalid_contract_and_missing_translation(self):
        for change, reason in ((dict(title=None), "invalid title"),
                               (dict(memoryGuidance=True), "invalid memoryGuidance"),
                               (dict(factory="unknown"), "factory"),
                               (dict(bits=0), "precision mismatch"),
                               (dict(bits=8), "incompatible operation, precision or message capability"),
                               (dict(orderedMessages=False), "incompatible operation, precision or message capability"),
                               (dict(operation="d.model.qwen38-27b"), "size/operation mismatch"),
                               (dict(manifestSHA256="a" * 64), "review the full manifest"),
                               (dict(manifest="../foreign.json"), self.node["id"] + "$")):
            with self.subTest(change=change), self.assertRaisesRegex(ValueError, reason):
                write(self.file, {**self.node, **change})
                generate(self.root)
        write(self.file, self.node)
        path = self.root / LANG / "en.json"
        doc = json.loads(path.read_bytes())
        del doc["strings"]["modelManagement.catalog.qwen35-9b-q4.memory"]
        write(path, doc)
        with self.assertRaisesRegex(ValueError, "translation"):
            generate(self.root)

    def test_each_text_manifest_pin_is_checked(self):
        baseline = generate(self.root, require_review=True)
        self.assertEqual(baseline, generate(self.root))
        for path in sorted(self.nodes.glob("*/node.json")):
            node = read(path)
            original = path.read_bytes()
            pin = node["manifestSHA256"]
            node["manifestSHA256"] = ("1" if pin[0] == "0" else "0") + pin[1:]
            with self.subTest(entry=node["id"]):
                write(path, node)
                with self.assertRaisesRegex(ValueError, "review the full manifest") as error:
                    generate(self.root)
                self.assertIn(node["id"], str(error.exception))
            path.write_bytes(original)

    def test_rejects_missing_processor_even_if_rehashed(self):
        path = self.root / RES / self.node["manifest"]
        obj = json.loads(path.read_bytes())
        obj["files"] = [f for f in obj["files"] if f["name"] != "preprocessor_config.json"]
        write(path, obj)
        self.node["manifestSHA256"] = hashlib.sha256(path.read_bytes()).hexdigest()
        write(self.file, self.node)
        with self.assertRaisesRegex(ValueError, "missing visual"):
            generate(self.root)


if __name__ == "__main__":
    unittest.main()
