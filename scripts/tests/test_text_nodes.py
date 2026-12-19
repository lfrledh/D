"""Negative and extension cases for the bundled text-node compiler. No model downloads."""
import hashlib
import json
import runpy
import shutil
import tempfile
import unittest
from pathlib import Path

TOOLS = runpy.run_path(str(Path(__file__).resolve().parents[1] / "generate-text-nodes.py"))
ROOT, RES, CATALOG = (TOOLS[k] for k in ("ROOT", "RESOURCES", "CATALOG"))
generate = TOOLS["generate"]
LANG = Path("Packages/UI/Sources/UI/Resources/Localization")


def write(file, value):
    file.write_text(json.dumps(value, ensure_ascii=False, indent=2) + "\n")


class TextNodes(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.nodes = self.root / "ModelNodes/Text"
        shutil.copytree(ROOT / "ModelNodes/Text", self.nodes)
        files = [RES / json.loads(p.read_bytes())["manifest"] for p in self.nodes.glob("*/node.json")]
        files.extend(p.relative_to(ROOT) for p in (ROOT / TOOLS["BACKEND"].parent / "Resources").glob("flux2-*-model.json"))
        for path in [CATALOG, LANG / "en.json", LANG / "zh-Hans.json", *files]:
            (self.root / path.parent).mkdir(exist_ok=True, parents=True)
            shutil.copyfile(ROOT / path, self.root / path)
        self.file = self.nodes / "qwen35-9b-q4/node.json"
        self.node = json.loads(self.file.read_bytes())

    def test_r3_observations_have_explicit_outcomes(self):
        import subprocess
        import sys
        audit = ROOT / "docs/investigations/D-1.0-NONVISUAL-R3/D-node-audit-6a3dc92.py"
        report = subprocess.run([sys.executable, "-B", str(audit)], cwd=ROOT,
                                text=True, capture_output=True, check=True).stdout
        lines = {line.split()[0]: line for line in report.splitlines() if line.strip()}
        expected = {
            "first": "ACCEPTED", "append": "ACCEPTED", "freeze": "ACCEPTED",
            "duplicate": "duplicate manifest", "replace": "existing catalog identity changed",
            "processor": "visual processor class", "context": "max_position_embeddings",
            "scale": "parameter scale mismatch", "validation": "previouslyVerified",
        }
        for name, reason in expected.items():
            with self.subTest(name=name):
                self.assertIn(reason, lines[name])
                if reason != "ACCEPTED":
                    self.assertIn("REJECTED", lines[name])
        # The audit clone still points at the original manifest and omits
        # locale materials. The paired valid case below checks all projections.
        self.assertIn("REJECTED", lines["image"])
        self.assertIn("image provenance mismatch", lines["image"])
        self.assertTrue(lines["freeze"].endswith(" 1"), lines["freeze"])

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
        import copy
        catalog = json.loads((self.root / CATALOG).read_bytes())
        original = next(e for e in catalog["entries"] if e["id"] == "flux2-klein-4b-bf16")
        entry = copy.deepcopy(original)
        manifest = json.loads((self.root / entry["provenance"]).read_bytes())
        manifest["revision"] = "a" * 40
        entry.update(id="qa-bf16", revision=manifest["revision"], workflowIdentity="image:" + manifest["revision"])
        path = Path(entry["provenance"]).with_name("flux2-qa-bf16-model.json")
        write(self.root / path, manifest)
        catalog["entries"].append(entry)
        write(self.root / CATALOG, catalog)
        with self.assertRaisesRegex(ValueError, "image provenance"):
            generate(self.root)
        entry["provenance"] = str(path)
        entry["acquisitionDisclosure"] = json.loads(json.dumps(entry["acquisitionDisclosure"]).replace(
            original["revision"], manifest["revision"]))
        write(self.root / CATALOG, catalog)
        for locale in ("zh-Hans", "en"):
            with self.assertRaisesRegex(ValueError, "image localization"):
                generate(self.root)
            file = self.root / LANG / (locale + ".json")
            lang = json.loads(file.read_bytes())
            for key in ("memory", "spec"):
                prefix = "modelManagement.catalog."
                lang["strings"][prefix + entry["id"] + "." + key] = lang["strings"][prefix + original["id"] + "." + key]
            write(file, lang)
        with self.assertRaisesRegex(ValueError, "scale source date"):
            generate(self.root)
        manifest["scaleCheckedAt"] = "2026-12-19"
        write(self.root / path, manifest)
        result = generate(self.root)
        for projection in (TOOLS["INDEX"], TOOLS["BACKEND"], CATALOG):
            self.assertIn(manifest["revision"], result[projection])
        self.assertEqual(result, generate(self.root))
        manifest["schemaVersion"] = True
        write(self.root / path, manifest)
        with self.assertRaisesRegex(ValueError, "image schema"):
            generate(self.root)

    def add_klein(self, kind="bf16", ident="qa-image", revision="a" * 40):
        catalog = json.loads((self.root / CATALOG).read_bytes())
        source = next(e for e in catalog["entries"] if e["id"] == "flux2-klein-4b-" + kind)
        def changed(data):
            return json.loads(json.dumps(data).replace(source["revision"], revision))
        entry = changed(source)
        manifest = changed(json.loads((self.root / source["provenance"]).read_bytes()))
        entry["id"] = ident
        entry["provenance"] = str(Path(entry["provenance"]).with_name("flux2-" + ident + "-model.json"))
        manifest["scaleCheckedAt"] = "2024-02-29"
        catalog["entries"].append(entry)
        write(self.root / CATALOG, catalog)
        write(self.root / entry["provenance"], manifest)
        for lang in ("en", "zh-Hans"):
            path = self.root / LANG / (lang + ".json")
            data = json.loads(path.read_bytes())
            for suffix in (".spec", ".memory"):
                prefix = "modelManagement.catalog."
                data["strings"][prefix + ident + suffix] = data["strings"][prefix + source["id"] + suffix]
            write(path, data)
        return catalog, entry, manifest

    def test_r4_q8extension_and_invalid_precision(self):
        original = generate(self.root)
        catalog, entry, manifest = self.add_klein("q8")
        output = generate(self.root)
        self.assertEqual(output, generate(self.root))
        self.assertEqual(json.loads(output[CATALOG])["entries"][:-1], json.loads(original[CATALOG])["entries"])
        self.assertTrue(all(entry["revision"] in text for text in output.values()))
        self.assertIn("q8: true", next(line for line in output[TOOLS["INDEX"]].splitlines() if "qa-image" in line))
        self.assertIn("true, true)", next(line for line in output[TOOLS["BACKEND"]].splitlines() if "qa-image" in line))
        del entry["imageProfile"]
        write(self.root / CATALOG, catalog)
        with self.assertRaisesRegex(ValueError, "adapter contract"):
            generate(self.root)

    def test_compiled_image_module_is_local_separate_and_pinned(self):
        catalog = json.loads((self.root / CATALOG).read_bytes())
        sample = next(e for e in catalog["entries"] if e["id"] == "flux2-klein-4b-q8")
        folder = self.root / "ModelNodes/Image/local-study"
        folder.mkdir(parents=True)
        file = folder / "module.json"
        contents = [{"path": "parameters.bin", "size": 32, "digestAlgorithm": "sha256", "sha256": "c"*64}]
        entry = dict(sample, id="local-study", repository="Example/Study", revision="c"*40, files=contents,
                     workflowIdentity="image:"+"c"*40, title="Study", provenance=str(file.relative_to(self.root)))
        entry.pop("imageProfile")
        catalog["entries"].append(entry)
        write(self.root / CATALOG, catalog)
        for loc in ("en.json", "zh-Hans.json"):
            path = self.root / LANG / loc
            obj = json.loads(path.read_bytes())
            for key in ("memory", "spec"):
                obj["strings"][f"modelManagement.catalog.local-study.{key}"] = "Study"
            write(path, obj)
        spec = dict(backendID="org.study.cpu", version="1.0", recipe="linear-v1", device="CPU",
                    precision="F32", operationVersion=1, operation=entry["workflowProfileID"],
                    identity=entry["workflowIdentity"], offered=True,
                    filesSHA256=hashlib.sha256(json.dumps(contents, sort_keys=True, separators=(",", ":")).encode()).hexdigest())
        write(file, spec)
        index = generate(self.root)
        self.assertIn("org.study.cpu", index[TOOLS["INDEX"]])
        self.assertNotIn(entry["revision"], index[TOOLS["BACKEND"]])
        for invalid in ["Example/..", "Example/测试", "./repo"]:
            entry["repository"] = invalid
            write(self.root / CATALOG, catalog)
            with self.assertRaisesRegex(ValueError, "module binding"):
                generate(self.root)
        entry["repository"] = "Example/Study"
        write(self.root / CATALOG, catalog)
        for change in [dict(operationVersion=2), dict(operation="d.model.language"), dict(filesSHA256="f"*64),
                       dict(identity="image:"+"b"*40), dict(backendID="../load")]:
            write(file, dict(spec, **change))
            with self.assertRaisesRegex(ValueError, "local-study"):
                generate(self.root)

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
        self.assertEqual(generate(self.root), out)
        self.assertTrue(all(entry["revision"] in text for text in out.values()))
        self.assertEqual(json.loads(out[CATALOG])["entries"][:-1], json.loads(before[CATALOG])["entries"])
        with self.assertRaisesRegex(ValueError, "unreviewed model registrations"):
            generate(self.root, require_review=True)
        history = self.nodes / "published-recipes.json"
        frozen = json.loads(history.read_bytes())
        frozen["releases"].append({"source": "fixture-a", "added": {entry["id"]: TOOLS["registration_digest"](entry, {})}})
        write(history, frozen)
        self.assertEqual(generate(self.root, require_review=True), out)
        path = self.root / entry["provenance"]
        for file in [path, self.root / CATALOG]:
            file.write_text(file.read_text().replace(entry["revision"], "b" * 40))
        stamp = (self.root / CATALOG).with_suffix(".sha256")
        stamp.write_text(hashlib.sha256((self.root / CATALOG).read_bytes()).hexdigest())
        with self.assertRaisesRegex(ValueError, "published model recipe"):
            generate(self.root)
        write(self.root / CATALOG, catalog)
        write(path, manifest)
        stamp.unlink()
        self.add_klein(ident="qa-next", revision="b" * 40)
        both = generate(self.root)
        self.assertEqual(len(json.loads(both[CATALOG])["entries"]), 22)
        for text in both.values():
            self.assertIn("a" * 40, text)
            self.assertIn("b" * 40, text)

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
            data["strings"]["modelManagement.catalog.qa-image.spec"] = "Klein 4B Q2"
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
        check = TOOLS["check_image_contracts"]
        check(ROOT, catalog)
        for entry in catalog["entries"]:
            if (entry.get("workflowIdentity") or "").startswith("image:"):
                f = entry["files"][-1]
                old = f["digestAlgorithm"]
                f["digestAlgorithm"] = "gitBlobSHA1" if old == "sha256" else "sha256"
                with self.subTest(entry=entry["id"]), self.assertRaisesRegex(ValueError, "image file mismatch"):
                    check(ROOT, catalog)
                f["digestAlgorithm"] = old
                entry["files"].reverse()
                with self.assertRaisesRegex(ValueError, "image file mismatch"):
                    check(ROOT, catalog)
                entry["files"].reverse()
                original = entry["workflowProfileID"]
                entry["workflowProfileID"] = ("d.image.generate" if original == "d.image.flux2-dev"
                                              else "d.image.flux2-dev")
                with self.assertRaisesRegex(ValueError, "image operation mismatch"):
                    check(ROOT, catalog)
                entry["workflowProfileID"] = original

    def test_same_contract_extension_and_withdrawal(self):
        baseline = generate(self.root)
        for target, expected in baseline.items():
            self.assertEqual((ROOT / target).read_bytes(), expected.encode())
        source = json.loads((self.root / RES / self.node["manifest"]).read_bytes())
        self.node = json.loads(json.dumps(self.node).replace(source["repository"], "example/extension")
                               .replace(source["revision"], "b" * 40))
        source.update(repository="example/extension", revision="b" * 40, directoryName="Extension")
        source["source"] = "https://huggingface.co/example/extension/tree/" + source["revision"]
        self.node.update(id="extension", manifest="extension.json", profileIndex=100,
                         catalogIndex=len(json.loads(baseline[CATALOG])["entries"]), previouslyVerified=False)
        new = self.nodes / "extension/node.json"
        new.parent.mkdir()
        path = self.root / RES / self.node["manifest"]
        for lang in ("en.json", "zh-Hans.json"):
            file = self.root / LANG / lang
            data = json.loads(file.read_bytes())
            for field in ("spec", "memory"):
                data["strings"]["modelManagement.catalog.extension." + field] = "Extension"
            write(file, data)
        def save():
            write(path, source)
            self.node["manifestSHA256"] = hashlib.sha256(path.read_bytes()).hexdigest()
            write(new, self.node)
        save()
        with self.assertRaisesRegex(ValueError, "duplicate manifest"):
            generate(self.root)
        weight = next(f for f in source["files"] if f["name"].endswith(".safetensors"))
        weight["checksum"] = "4" * 64
        save()
        result = generate(self.root)
        self.assertEqual(result, generate(self.root))
        self.assertEqual(json.loads(result[CATALOG])["entries"][:-1], json.loads(baseline[CATALOG])["entries"])
        self.node["offered"] = False
        save()
        inactive = generate(self.root)
        self.assertEqual(inactive[CATALOG], result[CATALOG])
        self.assertEqual(inactive[TOOLS["BACKEND"]], result[TOOLS["BACKEND"]])
        self.assertIn('catalogID: "extension", offered: false', inactive[TOOLS["INDEX"]])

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

        path = self.nodes / "qwen25-0.5b-q4/node.json"
        node = json.loads(path.read_bytes())
        source = json.loads((self.root / RES / node["manifest"]).read_bytes())
        old, new = source["revision"], "c" * 40
        for same in (False, True):
            name = "sibling" if same else "stranger"
            parent = self.nodes / name
            parent.mkdir()
            for lang in ("en.json", "zh-Hans.json"):
                loc = self.root / LANG / lang
                doc = json.loads(loc.read_bytes())
                doc["strings"]["modelManagement.catalog." + name + ".memory"] = "QA"
                write(loc, doc)
            repo = source["repository"] if same else "example/stranger"
            revision = new if same else "d" * 40
            def replace(obj):
                return json.loads(json.dumps(obj).replace(old, revision).replace(source["repository"], repo))
            extra = replace(source)
            extra["directoryName"] = name
            next(f for f in extra["files"] if f["name"].endswith(".safetensors"))["checksum"] = revision[:1] * 64
            proof = self.root / RES / (name + ".json")
            write(proof, extra)
            count = len(json.loads(generate(self.root)[CATALOG])["entries"])
            write(parent / "node.json", dict(replace(node), id=name, manifest=proof.name,
                  manifestSHA256=hashlib.sha256(proof.read_bytes()).hexdigest(),
                  previouslyVerified=False, profileIndex=count, catalogIndex=count))
            result = generate(self.root)
            self.assertEqual(result, generate(self.root))
            self.assertIn(f'id: "{repo}@{revision}"', result[TOOLS["INDEX"]])
            self.assertIn(f'catalogID: "{name}", offered: true, factory: .qwen2', result[TOOLS["INDEX"]])
            self.assertIn("text:" + old, result[CATALOG])
            original = json.loads((parent / "node.json").read_bytes())
            write(parent / "node.json", dict(original, previouslyVerified=True))
            with self.assertRaisesRegex(ValueError, "previouslyVerified"):
                generate(self.root)
            write(parent / "node.json", original)

    def test_rejects_invalid_contract_and_missing_translation(self):
        for change in (dict(title=None), dict(memoryGuidance=True), dict(factory="unknown"), dict(bits=0), dict(bits=8), dict(orderedMessages=False),
                       dict(operation="d.model.qwen38-27b"), dict(manifestSHA256="a" * 64),
                       dict(manifest="../foreign.json")):
            with self.subTest(change=change), self.assertRaises(ValueError):
                write(self.file, {**self.node, **change})
                generate(self.root)
        write(self.file, self.node)
        path = self.root / LANG / "en.json"
        doc = json.loads(path.read_bytes())
        del doc["strings"]["modelManagement.catalog.qwen35-9b-q4.memory"]
        write(path, doc)
        with self.assertRaisesRegex(ValueError, "translation"):
            generate(self.root)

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
