"""Registration material checks. Work only on disposable catalog inputs."""
import copy
import hashlib
import json
import runpy
import shutil
import struct
import unittest
from pathlib import Path

fixture = runpy.run_path(str(Path(__file__).with_name("test_text_nodes.py")))
tools = fixture["TOOLS"]
write, read = fixture["write"], tools["read"]
catalog, languages = tools["CATALOG"], fixture["LANG"]
generate = tools["generate"]


def digest(data):
    return hashlib.sha256(data).hexdigest()


class ModelMaterials(unittest.TestCase):
    fresh_id = fixture["TextNodes"].fresh_id
    fresh_revision = fixture["TextNodes"].fresh_revision
    copy_labels = fixture["TextNodes"].copy_labels

    def setUp(self):
        fixture["TextNodes"].setUp(self)
        for module in (tools["ROOT"] / "ModelNodes/Image").glob("*/module.json"):
            target = self.root / module.relative_to(tools["ROOT"])
            if not target.exists():
                target.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(module, target)
        self.locales = [self.root / languages / name for name in ("en.json", "zh-Hans.json")]
        self.original = read(self.root / catalog)
        self.entries = self.original["entries"]
        self.history = self.nodes / "published-recipes.json"

    def fresh(self, stem):
        ids = {e["id"] for e in self.entries}
        while stem in ids:
            stem += "-more"
        return stem

    def localize(self, path, changes):
        doc = read(path)
        doc["strings"].update(changes)
        write(path, doc)

    def klein(self, kind):
        ident = self.fresh("materials-" + kind)
        revision = digest(ident.encode())[:40]
        data, entry, manifest = fixture["TextNodes"].add_klein(self, kind, ident, revision)
        self.original = data
        self.entries = data["entries"]
        return entry, manifest

    def store(self, entry, manifest, *, review=False):
        write(self.root / entry["provenance"], manifest)
        write(self.root / catalog, self.original)
        if review:
            history = read(self.history)
            pin = tools["registration_digest"](entry, {})
            history["releases"].append(dict(source="materials-fixture", added={entry["id"]: pin},
                                            catalogSHA256=digest((self.root / catalog).read_bytes())))
            write(self.history, history)

    def module(self, name="Charcoal", *, local=False, value=1):
        """Construct a complete independent CPU declaration, including its two languages."""
        ident = self.fresh("materials-" + name.lower())
        data = struct.pack("<8f", *([value] * 8))
        files = [dict(path="points.bin", size=len(data), sha256=digest(data), digestAlgorithm="sha256")]
        revision = digest(data)[:40] if local else digest(ident.encode())[:40]
        repo = ("local-only/" if local else "Example/") + name
        path = Path("ModelNodes/Image") / ident / "module.json"
        (self.root / path.parent).mkdir(parents=True)
        spec = dict(backendID="org.materials.cpu", version="1.0", device="CPU", precision="F32",
                    operationVersion=1, operation="d.image.generate", recipe="points-v1", offered=True,
                    identity="image:" + revision,
                    filesSHA256=digest(json.dumps(files, sort_keys=True, separators=(",", ":")).encode()))
        summary = "modelAcquisition.summary." + ident
        component = dict(id="weights", scopes=["weights"], license=None, summaryKey=summary,
                         sources=[dict(url=f"https://huggingface.co/{repo}/tree/{revision}",
                                       revision=revision, sha256=None, evidence="unverified")])
        if local:
            component.pop("license")
            component.update(scopes=["points.bin"], summaryKey=summary + ".training", sources=[
                dict(url="https://storage.googleapis.com/cvdf-datasets/mnist/train-images-idx3-ubyte.gz",
                     evidence="MNIST IDX gzip MD5 f68b3c2dcbeaaa9fbdd348bbdeb94873"),
                dict(url="https://storage.googleapis.com/cvdf-datasets/mnist/train-labels-idx1-ubyte.gz",
                     evidence="MNIST IDX gzip MD5 d53e105ee54ea40749a09fcbcd1e9432")])
        disclosure = dict(version=1, commercialUse="unverified", licenseFee="notStated",
                          checkedAt="2024-02-29", access="unverified" if local else "publicRepository",
                          summaryKey=summary, components=[component])
        title = name + " · F32"
        entry = dict(id=ident, title=title, repository=repo, revision=revision, files=files,
                     provenance=str(path), preparation="none", modelSpec=title, memoryGuidance="CPU",
                     workflowIdentity=spec["identity"], workflowProfileID=spec["operation"],
                     acquisitionDisclosure=disclosure)
        self.entries.append(entry)
        prefix = "modelManagement.catalog." + ident + "."
        for lang, message, training in zip(self.locales, ("Commercial use is unverified.", "商用资格未核实。"),
                                           ("Fitted locally from MNIST.", "使用 MNIST 在本地拟合。")):
            self.localize(lang, {prefix + "spec": title, prefix + "memory": "CPU", summary: message,
                                 summary + ".training": training})
        self.store(entry, spec)
        return entry, spec

    def test_r51_dev_and_klein_reviewed_materials(self):
        reviewed = fixture["ReviewedCatalog"](self)
        dev = next(e for e in self.entries if e.get("workflowProfileID") == "d.image.flux2-dev")
        q8 = next(e for e in self.entries if e["id"] == "flux2-klein-4b-q8")
        bf16 = next(e for e in self.entries if e["id"] == "flux2-klein-4b-bf16")
        apache = "modelAcquisition.summary.apache"
        for entry in (dev, q8):
            key = entry["acquisitionDisclosure"]["summaryKey"]
            location = ("entries", self.entries.index(entry), "acquisitionDisclosure")
            with self.subTest(model=entry["id"], field="summaryKey"):
                reviewed.reject(self.root / catalog, (*location, "summaryKey"), apache, "license")
            for path in self.locales:
                strings = read(path)["strings"]
                with self.subTest(model=entry["id"], locale=path.name, field=key):
                    reviewed.reject(path, ("strings", key), strings[apache], "license")

        for path, extra in zip(self.locales, (" All terms for this copy are verified.", "该副本的全部条件现已核实。")):
            for suffix in ("flux", "exactCopyUnknown"):
                key = "modelAcquisition.summary." + suffix
                with self.subTest(locale=path.name, claim=suffix):
                    reviewed.reject(path, ("strings", key), read(path)["strings"][key] + extra, "license")

        # Use real peer labels. A BF16 label alone does not identify Dev.
        for path in self.locales:
            strings = read(path)["strings"]
            dev_key = f'modelManagement.catalog.{dev["id"]}.spec'
            with self.subTest(model=dev["id"], locale=path.name, precision="Q8"):
                reviewed.reject(path, ("strings", dev_key), "FLUX.2 Dev · Q8", "precision")
            for entry, peer in ((dev, q8), (dev, bf16), (q8, bf16), (bf16, q8)):
                with self.subTest(model=entry["id"], locale=path.name, peer=peer["id"]):
                    key = f'modelManagement.catalog.{entry["id"]}.spec'
                    wrong = strings[f'modelManagement.catalog.{peer["id"]}.spec']
                    reviewed.reject(path, ("strings", key), wrong, "precision")

    def test_r51_dev_access_after_catalog_repin(self):
        reviewed = fixture["ReviewedCatalog"](self)
        for model in ("flux2-dev-bf16", "flux2-klein-4b-q8"):
            index = next(i for i, e in enumerate(self.entries) if e["id"] == model)
            for invalid in ("publicRepo", "invented"):
                with self.subTest(model=model, access=invalid):
                    reviewed.reject(self.root / catalog, ("entries", index, "acquisitionDisclosure", "access"),
                                    invalid, "access")

    def test_g04_klein_summary_component_and_rights(self):
        entry, _ = self.klein("q8")
        generate(self.root)
        d = entry["acquisitionDisclosure"]
        component = d["components"][0]
        for obj, key, wrong in (
                (d, "summaryKey", "modelAcquisition.summary.apache"),
                (component, "summaryKey", "modelAcquisition.summary.apache"),
                (component, "license", "Apache-2.0"),
                (d, "licenseFee", "royaltyFreeWithinTerms"),
                (d, "commercialUse", "permittedWithConditions"),
                (d, "access", "unverified"), (d, "version", True)):
            old = obj[key]
            obj[key] = wrong
            write(self.root / catalog, self.original)
            with self.subTest(key=key), self.assertRaisesRegex(ValueError, "license|source mismatch"):
                generate(self.root)
            obj[key] = old

    def test_g04_real_words_under_unchanged_keys(self):
        generate(self.root, require_review=True)
        for path in self.locales:
            original = read(path)
            prefix = "modelAcquisition.summary."
            for key, other in (("apache", "quantizedUnknown"), ("quantizedUnknown", "apache")):
                self.localize(path, {prefix + key: original["strings"][prefix + other]})
                with self.subTest(lang=path.name, key=key), self.assertRaisesRegex(ValueError, "license summary"):
                    generate(self.root, require_review=True)
                write(path, original)

    def test_g04_card_is_not_license_text(self):
        check = tools["check_license_evidence"]
        frozen = read(self.nodes / "compatibility-725fcff.json")
        card = dict(evidence="fixedPublisherModelCard")
        check("fixture", b"---\nlicense: apache-2.0\n---\n", card, frozen)
        with self.assertRaisesRegex(ValueError, "license declaration"):
            check("fixture", b"---\nlicense: other\n---\nlicense: apache-2.0", card, frozen)
        fake = b"Apache-2.0"
        with self.assertRaisesRegex(ValueError, "unreviewed license text"):
            check("fixture", fake, dict(evidence="fixedLicenseText", sha256=digest(fake)), frozen)

    def test_g04_unverified_module_cannot_claim_commercial_rights(self):
        entry, _ = self.module()
        key = entry["acquisitionDisclosure"]["summaryKey"]
        reviewed = fixture["ReviewedCatalog"](self, added=entry["id"])
        disclosure = fixture["entries"](reviewed.control)[-1]["acquisitionDisclosure"]
        self.assertEqual(disclosure["commercialUse"], "unverified")
        self.assertIsNone(disclosure["components"][0]["license"])
        for path, extra in zip(self.locales, (" Commercial use is permitted.", "允许商用。")):
            with self.subTest(lang=path.name):
                reviewed.reject(path, ("strings", key), read(path)["strings"][key] + extra, "license summary")

    def test_g05_rehashed_shards_after_review(self):
        for kind in ("q8", "bf16"):
            for length in (9, 128):
                entry, manifest = self.klein(kind)
                for row in (entry, manifest):
                    weights = [f for f in row["files"] if f["path"].endswith(".safetensors")]
                    self.assertEqual(len(weights), 4)
                    for f in weights:
                        f.update(size=length, sha256=digest(f["path"].encode() + bytes(length)))
                baseline = read(self.history)
                self.store(entry, manifest, review=True)
                with self.subTest(kind=kind, length=length), self.assertRaisesRegex(ValueError, "invalid weight"):
                    generate(self.root, require_review=True)
                write(self.history, baseline)
                self.entries.remove(entry)
                write(self.root / catalog, self.original)
                (self.root / entry["provenance"]).unlink()

    def test_g05_layout_checks_each_shard_and_its_configuration(self):
        entry, manifest = self.klein("bf16")
        for row in (entry, manifest):
            for f in row["files"]:
                if f["path"].endswith(".safetensors"):
                    f["sha256"] = digest(f["path"].encode())
        self.store(entry, manifest, review=True)
        generate(self.root, require_review=True)
        for path in ("text_encoder/config.json", "text_encoder/model.safetensors.index.json", None):
            altered = copy.deepcopy((entry, manifest))
            for row in altered:
                if path:
                    f = next(f for f in row["files"] if f["path"] == path)
                    f["sha256"] = "1" * len(f["sha256"])
                else:
                    a, b = [f for f in row["files"] if f["path"].endswith(".safetensors")][:2]
                    a["size"], b["size"] = b["size"], a["size"]
            self.entries[-1] = altered[0]
            self.store(*altered)
            with self.subTest(path=path), self.assertRaisesRegex(ValueError, "weight layout metadata|weight sizes"):
                generate(self.root)

    def test_g05_tiny_metadata_and_wrong_quantization(self):
        entry, manifest = self.klein("q8")
        for row in (entry, manifest):
            note = next(f for f in row["files"] if f["path"] == "tokenizer/chat_template.jinja")
            note.update(size=9, sha256=digest(b"{{ 'x' }}"))
        self.store(entry, manifest)
        generate(self.root)
        for row in (entry, manifest):
            quant = next(f for f in row["files"] if f["path"] == "quantization.json")
            quant["sha256"] = digest(b"wrong quantization")
        self.store(entry, manifest)
        with self.assertRaisesRegex(ValueError, "weight layout metadata quantization.json"):
            generate(self.root)

    def test_g05_frozen_text_index_with_new_revision_and_digests(self):
        source = read(self.nodes / "qwen35-9b-bf16/node.json")
        manifest = read(self.root / tools["RESOURCES"] / source["manifest"])
        ident = self.fresh("materials-text")
        revision = digest(ident.encode())[:40]
        node, manifest = json.loads(json.dumps([source, manifest]).replace(manifest["revision"], revision))
        node.update(id=ident, manifest=ident + ".json", catalogIndex=len(self.entries), previouslyVerified=False,
                    profileIndex=1 + max(read(p)["profileIndex"] for p in self.nodes.glob("*/node.json")))
        for lang in self.locales:
            strings = read(lang)["strings"]
            self.localize(lang, {f"modelManagement.catalog.{ident}.{key}":
                                 strings[f"modelManagement.catalog.{source['id']}.{key}"] for key in ("spec", "memory")})
        path = self.root / tools["RESOURCES"] / node["manifest"]
        (self.nodes / ident).mkdir()
        weights = [f for f in manifest["files"] if f["name"].endswith(".safetensors")]
        self.assertEqual(len(weights), 4)
        for length in (None, 9, 128):
            for f in weights:
                if length:
                    f["size"] = length
                f["checksum"] = digest(str((length, f["name"])).encode())
            write(path, manifest)
            node["manifestSHA256"] = digest(path.read_bytes())
            write(self.nodes / ident / "node.json", node)
            if length is None:
                self.assertIn(revision, generate(self.root)[catalog])
            else:
                with self.subTest(length=length), self.assertRaisesRegex(ValueError, "weight layout for text index"):
                    generate(self.root)

    def test_g05_new_tensor_map_accounts_for_packing_and_each_shard(self):
        node = dict(id="tiny", factory="qwen2")
        config = dict(hidden_size=64, intermediate_size=64, num_hidden_layers=1,
                      num_attention_heads=1, num_key_value_heads=1, vocab_size=64,
                      tie_word_embeddings=True, quantization=dict(bits=4, group_size=64))
        base = "model.layers.0."
        matrices = ["model.embed_tokens"] + [base + "mlp." + p + "_proj" for p in ("up", "down", "gate")]
        matrices += [base + "self_attn." + p + "_proj" for p in ("q", "k", "v", "o")]
        table = {m + "." + key: "a" for m in matrices for key in ("weight", "biases", "scales")}
        table.update({base + "self_attn." + p + "_proj.bias": "b" for p in ("q", "k", "v")})
        table.update({name + ".weight": "b" for name in
                      ("model.norm", base + "input_layernorm", base + "post_attention_layernorm")})
        # Eight 64-square packed matrices with two half-precision vectors per matrix.
        packed, vectors = 8 * (2048 + 2 * 128), 6 * 128
        index = dict(weight_map=table, metadata=dict(total_size=packed + vectors))
        files = dict(a=dict(size=packed + 4096), b=dict(size=vectors + 1024))
        check = tools["check_tensor_index"]
        check(node, files, index, config)
        with self.assertRaisesRegex(ValueError, "weight size for b"):
            check(node, dict(files, b=dict(size=vectors)), index, config)
        with self.assertRaisesRegex(ValueError, "total_size"):
            check(node, files, dict(index, metadata=dict(total_size=packed)), config)
        table.pop("model.norm.weight")
        with self.assertRaisesRegex(ValueError, "tensor layout"):
            check(node, files, index, config)

    def test_g06_module_labels_in_both_languages_and_catalog(self):
        entry, spec = self.module()
        second, _ = self.module("Graphite", value=2)
        outputs = generate(self.root)
        for row in (entry, second):
            self.assertIn(row["id"], outputs[tools["INDEX"]])
        self.assertEqual(outputs, generate(self.root))
        for path in self.locales:
            before = read(path)
            for suffix, label, reason in (("spec", "Klein 4B Q8", "precision"),
                                          ("spec", "Charcoal F32 · Q8", "precision"),
                                          ("spec", "Graphite F32", "title"),
                                          ("memory", "GPU only", "device")):
                self.localize(path, {"modelManagement.catalog." + entry["id"] + "." + suffix: label})
                with self.subTest(lang=path.name, label=label), self.assertRaisesRegex(ValueError, reason):
                    generate(self.root)
                write(path, before)
        for field in ("modelSpec", "title"):
            old = entry[field]
            entry[field] = "Klein 4B Q8"
            self.store(entry, spec)
            with self.subTest(field=field), self.assertRaisesRegex(ValueError, "precision mismatch"):
                generate(self.root)
            entry[field] = old

    def test_g07_calendar_for_module_and_text(self):
        entry, spec = self.module()
        for obj in (self.node["scale"], self.node["acquisitionDisclosure"], entry["acquisitionDisclosure"]):
            obj["checkedAt"] = "2024-02-29"
            write(self.file, self.node)
            self.store(entry, spec)
            generate(self.root)
            obj["checkedAt"] = "2026-02-29"
            write(self.file, self.node)
            self.store(entry, spec)
            with self.assertRaisesRegex(ValueError, "invalid .*checkedAt"):
                generate(self.root)
            obj["checkedAt"] = "2024-02-29"

    def test_g08_foreign_origin_and_forged_evidence(self):
        entry, spec = self.module()
        other, _ = self.module("Pastel", value=2)
        generate(self.root)
        own, foreign = [e["acquisitionDisclosure"]["components"][0]["sources"][0] for e in (entry, other)]
        for key, value in (("url", foreign["url"]), ("revision", foreign["revision"]),
                           ("evidence", "fixedLicenseText"), ("sha256", "f" * 64)):
            previous = own[key]
            own[key] = value
            self.store(entry, spec)
            with self.subTest(field=key), self.assertRaisesRegex(ValueError, "module source mismatch"):
                generate(self.root)
            own[key] = previous
        own.update(foreign)
        self.store(entry, spec)
        with self.assertRaisesRegex(ValueError, "module source mismatch"):
            generate(self.root)

    def test_g08_shared_dataset_separate_local_weights(self):
        first, spec = self.module(local=True)
        second, _ = self.module("Pastel", local=True, value=2)
        self.assertNotEqual(first["revision"], second["revision"])
        generate(self.root)
        component = first["acquisitionDisclosure"]["components"][0]
        source = component["sources"][0]
        for obj, key, wrong in ((component, "scopes", ["other.bin"]), (source, "evidence", "unverified"),
                                (source, "evidence", "MNIST IDX gzip MD5 " + "a" * 32),
                                (source, "url", "https://example.org/foreign.bin"),
                                (component, "sources", [])):
            old = obj[key]
            obj[key] = wrong
            self.store(first, spec)
            with self.subTest(field=key), self.assertRaisesRegex(ValueError, "source"):
                generate(self.root)
            obj[key] = old


if __name__ == "__main__":
    unittest.main()
