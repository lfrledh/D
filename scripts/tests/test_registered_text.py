"""Compiled text v1. add_text_module is a standalone declaration example
using synthetic publisher coordinates and a 16-byte CPU transition table.
Binary format checks and execution belong to the compiled implementation.
"""
import json
import runpy
import shutil
import struct
import subprocess
import sys
import unittest
from pathlib import Path

fixture = runpy.run_path(str(Path(__file__).with_name("test_text_nodes.py")))
tools = fixture["TOOLS"]
generate, read, write, digest = tools["generate"], tools["read"], fixture["write"], fixture["digest"]
CATALOG, INDEX, BACKEND = (tools[k] for k in ("CATALOG", "INDEX", "BACKEND"))
EXTENSION = "\nextension CompiledTextRegistration {\n"


def canonical_digest(value):
    return digest(json.dumps(value, sort_keys=True, separators=(",", ":")).encode())


class RegisteredText(unittest.TestCase):
    fresh_id = fixture["TextNodes"].fresh_id
    fresh_revision = fixture["TextNodes"].fresh_revision
    copy_labels = fixture["TextNodes"].copy_labels

    def setUp(self):
        fixture["TextNodes"].setUp(self)
        self.catalog = self.root / CATALOG
        self.history = self.nodes / "published-recipes.json"
        self.stamp = self.catalog.with_suffix(".sha256")
        shutil.copyfile(tools["ROOT"] / CATALOG.with_suffix(".sha256"), self.stamp)
        self.locales = [self.root / fixture["LANG"] / name for name in ("en.json", "zh-Hans.json")]
        self.before = generate(self.root, require_review=True)
        self.assertEqual(self.before[CATALOG].encode(), self.catalog.read_bytes())
        self.assertEqual(digest(self.catalog.read_bytes()), self.stamp.read_text().strip())
        self.assertEqual(self.before[BACKEND].encode(), (tools["ROOT"] / BACKEND).read_bytes())
        self.assertEqual(self.before[INDEX].split(EXTENSION)[0],
                         (tools["ROOT"] / INDEX).read_text().split(EXTENSION)[0])
        self.document = read(self.catalog)
        self.engine = "org.example." + self.fresh_id("tiny-text")
        self.operation = "d.model." + self.fresh_id("tiny-text")

    def add_text_module(self, value=1, *, local=False):
        ident = self.fresh_id("tiny-text")
        path = Path("ModelNodes/TextModules") / ident / "module.json"
        (self.root / path.parent).mkdir(parents=True)
        data = struct.pack("<4f", 0, value, value, 0)
        files = [dict(path="transitions.bin", size=len(data), digestAlgorithm="sha256", sha256=digest(data))]
        repo = ("local-only/" if local else "Example/") + ident
        revision = digest(data)[:40] if local else self.fresh_revision(ident)
        spec = dict(contractVersion=1, identity="text:" + revision, filesSHA256=canonical_digest(files),
                    backendID=self.engine, version="1.0", operation=self.operation, device="CPU",
                    precision="F32", offered=True, maximumPromptTokens=96, maximumOutputTokens=32,
                    contextTokens=128, defaultInput=64, defaultOutput=16, temperature=0.5, topP=1.0,
                    orderedMessages=False, rewrite=False, layered=False)
        summary = "modelAcquisition.summary." + ident
        source = dict(url=f"https://huggingface.co/{repo}/tree/{revision}", revision=revision,
                      sha256=None, evidence="unverified")
        component = dict(id="weights", scopes=["weights"], license=None, summaryKey=summary + ".weights",
                         sources=[source])
        if local:
            component.update(scopes=["transitions.bin"], sources=[
                dict(url="https://example.org/TinyCorpus/tokens.txt",
                     evidence="TinyCorpus tokens SHA256 " + digest(b"ABAB"))])
        disclosure = dict(version=1, checkedAt="2026-12-19", commercialUse="unverified", licenseFee="notStated",
                          access="unverified" if local else "publicRepository",
                          summaryKey=summary, components=[component])
        title = ident + " · F32"
        entry = dict(id=ident, repository=repo, revision=revision, title=title, provenance=path.as_posix(),
                     workflowIdentity=spec["identity"], workflowProfileID=spec["operation"],
                     preparation="none", files=files, acquisitionDisclosure=disclosure,
                     memoryGuidance="CPU", modelSpec=title + " · CPU")
        self.document["entries"].append(entry)
        prefix = f"modelManagement.catalog.{ident}."
        for locale, memory, terms, weights in (
                (self.locales[0], "CPU, peak memory unmeasured.", "Commercial use unverified.",
                 "Trained on TinyCorpus." if local else "Weight license unverified."),
                (self.locales[1], "CPU，内存峰值未测。", "商用资格未核实。",
                 "使用 TinyCorpus 训练。" if local else "权重许可未核实。")):
            doc = read(locale)
            doc["strings"].update({prefix + "spec": entry["modelSpec"], prefix + "memory": memory,
                                   summary: terms, component["summaryKey"]: weights})
            write(locale, doc)
        write(self.root / path, spec)
        write(self.catalog, self.document)
        return entry, spec

    def test_minimal_cpu_projection_and_withdrawal(self):
        entry, spec = self.add_text_module()
        output = generate(self.root)
        self.assertEqual(output, generate(self.root))
        self.assertEqual(output[BACKEND], self.before[BACKEND])
        self.assertEqual(fixture["entries"](output), fixture["entries"](self.before) + [entry])
        prefix, extension = output[INDEX].split(EXTENSION)
        self.assertEqual(prefix, self.before[INDEX].split(EXTENSION)[0])
        self.assertIn("public static let all: [CompiledTextRegistration] = [", extension)
        line = (f'        .init(id: "{entry["id"]}", repository: "{entry["repository"]}", '
                f'revision: "{entry["revision"]}", title: "{entry["title"]}", '
                f'backendID: "{self.engine}", version: "1.0", operation: "{self.operation}", '
                'device: "CPU", precision: "F32", offered: true, maximumPromptTokens: 96, '
                'maximumOutputTokens: 32, contextTokens: 128, defaultInput: 64, defaultOutput: 16, '
                'temperature: 0.5, topP: 1.0, orderedMessages: false, rewrite: false, layered: false)')
        self.assertEqual([s.rstrip(",") for s in extension.splitlines() if entry["revision"] in s], [line])
        path = self.root / entry["provenance"]
        write(path, dict(spec, offered=False))
        withdrawn = generate(self.root)
        changed = output[INDEX].replace(line, line.replace("offered: true", "offered: false"))
        self.assertEqual(withdrawn, {**output, INDEX: changed})
        write(path, spec)
        self.assertEqual(generate(self.root), output)

    def test_r51_text_backend_ids_and_access_after_review(self):
        entry, spec = self.add_text_module()
        reviewed = fixture["ReviewedCatalog"](self, added=entry["id"])
        self.assertIn(f'backendID: "{spec["backendID"]}"', reviewed.control[INDEX])
        for backend in sorted(tools["RESERVED_BACKEND_IDS"].union(tools["FACTORIES"])):
            with self.subTest(backend=backend):
                reviewed.reject(self.root / entry["provenance"], ("backendID",), backend,
                                "reserved backendID")
        reviewed.reject(self.catalog, ("entries", -1, "acquisitionDisclosure", "access"),
                        "publicRepo", "access")

    def test_real_cli_review_and_pins(self):
        script = self.root / "scripts/generate-text-nodes.py"
        script.parent.mkdir()
        shutil.copyfile(tools["ROOT"] / script.relative_to(self.root), script)

        def cli(*args, failure=None):
            result = subprocess.run([sys.executable, "-B", str(script), *args], cwd=self.root,
                                    capture_output=True, text=True, timeout=30)
            if failure:
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(failure, result.stderr)
            else:
                self.assertEqual(result.returncode, 0, result.stderr)

        cli("--write")
        cli("--review")
        entry, spec = self.add_text_module()
        stamp = self.stamp.read_bytes()
        history = self.history.read_bytes()
        cli("--write", failure="release digest requires review")
        self.assertEqual(self.stamp.read_bytes(), stamp)
        self.assertEqual(self.history.read_bytes(), history)
        cli("--review", failure="unreviewed model registrations")
        # Reconstruct the manual pin independently. Never update the audited release.
        immutable = {k: v for k, v in spec.items() if k != "offered"}
        pin = canonical_digest([tools["registration_digest"](entry, {}), immutable])
        self.assertEqual(pin, tools["module_registration_digest"](entry, spec))
        releases = read(self.history)
        sha = digest(self.catalog.read_bytes())
        releases["releases"].append(dict(source="test-text-v1", catalogSHA256=sha, added={entry["id"]: pin}))
        write(self.history, releases)
        cli("--review", failure="release digest requires review")
        self.stamp.write_text(sha + "\n")
        cli("--review")
        cli()
        path = self.root / entry["provenance"]
        write(path, dict(spec, offered=False))
        cli("--review", failure="stale")
        cli("--write")
        cli("--review")
        write(path, dict(spec, rewrite=True))
        cli("--write", failure="published model recipe changed")
        write(path, spec)
        cli("--write")
        cli("--review")
        self.document["entries"].pop()
        write(self.catalog, self.document)
        path.unlink()
        cli("--write", failure="published model recipe changed or removed")

    def test_same_operation_two_models_and_conflicts(self):
        first, one = self.add_text_module()
        second, two = self.add_text_module(2)
        output = generate(self.root)
        self.assertEqual(fixture["entries"](output), fixture["entries"](self.before) + [first, second])
        self.assertEqual(output[INDEX].count(f'backendID: "{self.engine}"'), 2)
        for changes, reason in (
                (dict(version="2.0"), "conflicting implementation versions"),
                (dict(rewrite=True), "conflicting text contracts"),
                (dict(backendID="org.example.other"), "conflicting text contracts"),
                (dict(defaultOutput=8), "conflicting text contracts"),
                (dict(orderedMessages=True), "conflicting text contracts"),
                (dict(filesSHA256=one["filesSHA256"]), "duplicate module files")):
            with self.subTest(changes=changes):
                if "filesSHA256" in changes:
                    second["files"] = first["files"]
                    write(self.catalog, self.document)
                write(self.root / second["provenance"], dict(two, **changes))
                with self.assertRaisesRegex(ValueError, reason) as error:
                    generate(self.root)
                for row in (first, second):
                    self.assertIn(row["id"], str(error.exception))

    def test_builtin_operations_remain_reserved_after_withdrawal(self):
        entry, spec = self.add_text_module()
        for operation in ("d.text.confirm", "d.text.input", "d.text.template", "d.text.remove-blank-lines"):
            for offered in (False, True):
                with self.subTest(operation=operation, offered=offered):
                    entry["workflowProfileID"] = operation
                    write(self.catalog, self.document)
                    write(self.root / entry["provenance"], dict(spec, operation=operation, offered=offered))
                    with self.assertRaisesRegex(ValueError, "reserved text operation"):
                        generate(self.root)

    def test_typed_contract_and_no_implicit_features(self):
        entry, spec = self.add_text_module()
        path = self.root / entry["provenance"]
        for change, reason in (
                (dict(contractVersion=True), "contract"), (dict(contractVersion=2), "contract"),
                (dict(offered=0), "offered"), (dict(device="NPU"), "device"),
                (dict(backendID="../escape"), "backendID"), (dict(backendID="qwen2"), "reserved backendID"),
                (dict(operation="d.model.language"), "reserved text operation"),
                (dict(operation="d.text.rewrite"), "reserved text operation"),
                (dict(operation="d.image.generate"), "reserved text operation"),
                (dict(maximumOutputTokens=0), "maximumOutputTokens"), (dict(defaultInput=True), "defaultInput"),
                (dict(contextTokens=2**63), "contextTokens"), (dict(defaultOutput=33), "token budget"),
                (dict(contextTokens=100, defaultInput=96), "token budget"),
                (dict(temperature=float("nan")), "temperature"), (dict(temperature=-1), "temperature"),
                (dict(topP=0), "topP"), (dict(topP=True), "topP"), (dict(topP=1.01), "topP"),
                (dict(rewrite=1), "rewrite"), (dict(orderedMessages="yes"), "orderedMessages"),
                (dict(layered=0), "layered"), (dict(identity="text:" + "a"*40), "module binding"),
                *(({key: False}, "contract") for key in ("thinking", "tools", "template", "vision", "seed"))):
            with self.subTest(change=change):
                write(path, dict(spec, **change))
                with self.assertRaisesRegex(ValueError, reason):
                    generate(self.root)
        write(path, dict(spec, orderedMessages=True, rewrite=True, layered=True))
        self.assertIn("orderedMessages: true, rewrite: true, layered: true", generate(self.root)[INDEX])

    def test_catalog_join_and_inventory(self):
        entry, spec = self.add_text_module()
        path = self.root / entry["provenance"]
        generate(self.root)
        path.unlink()
        with self.assertRaisesRegex(ValueError, "missing text modules"):
            generate(self.root)
        write(path, spec)
        self.document["entries"].pop()
        write(self.catalog, self.document)
        with self.assertRaisesRegex(ValueError, "text module binding"):
            generate(self.root)
        self.document["entries"].append(entry)
        for changes in (dict(workflowProfileID="d.model.other"), dict(provenance="other"),
                        dict(offered=True), dict(preparation="convert"), dict(localPreparedOnly=True),
                        dict(repository="../other"), dict(workflowIdentity="text:" + "0"*40)):
            with self.subTest(changes=changes):
                self.document["entries"][-1] = dict(entry, **changes)
                write(self.catalog, self.document)
                with self.assertRaisesRegex(ValueError, "text module binding"):
                    generate(self.root)
        self.document["entries"][-1] = entry
        file = entry["files"][0]
        entry["files"] = [dict(file, sha256=digest(b"other"))]
        write(self.catalog, self.document)
        with self.assertRaisesRegex(ValueError, "module digest"):
            generate(self.root)
        for files in ([], [dict(file, path="../weights")], [file, dict(file, path=file["path"].upper())],
                      [dict(file, path="file/child"), dict(file, path="FILE")],
                      [dict(file, url="https://example.org")], [dict(file, size=True)],
                      [dict(file, sha256="a"*63)], [dict(file, digestAlgorithm="unknown")]):
            with self.subTest(files=files):
                entry["files"] = files
                write(self.catalog, self.document)
                write(path, dict(spec, filesSHA256=canonical_digest(files)))
                with self.assertRaisesRegex(ValueError, "module (digest|file|fields)"):
                    generate(self.root)
        entry["files"] = [file, dict(file, path="other.bin", sha256=digest(b"other"), size=5)]
        write(path, dict(spec, filesSHA256=canonical_digest(entry["files"])))
        write(self.catalog, self.document)
        generate(self.root)
        entry["files"].reverse()
        write(self.catalog, self.document)
        with self.assertRaisesRegex(ValueError, "module digest"):
            generate(self.root)

    def test_local_source_and_bilingual_materials(self):
        entry, spec = self.add_text_module(local=True)
        generate(self.root)
        disclosure = entry["acquisitionDisclosure"]
        prefix = "modelManagement.catalog." + entry["id"] + "."
        for path in self.locales:
            original = read(path)
            for key, value, reason in ((prefix + "spec", "Other · F32", "title mismatch"),
                                       (prefix + "spec", "Other · BF16", "precision mismatch"),
                                       (prefix + "memory", "GPU", "device mismatch"),
                                       (prefix + "memory", "", "localization missing"),
                                       (disclosure["summaryKey"], "Commercial use allowed", "license summary")):
                with self.subTest(locale=path.name, key=key, value=value):
                    doc = read(path)
                    doc["strings"][key] = value
                    write(path, doc)
                    with self.assertRaisesRegex(ValueError, reason):
                        generate(self.root)
                    write(path, original)
        entry["files"][0]["sha256"] = digest(b"changed")
        write(self.root / entry["provenance"], dict(spec, filesSHA256=canonical_digest(entry["files"])))
        write(self.catalog, self.document)
        with self.assertRaisesRegex(ValueError, "local weight source mismatch"):
            generate(self.root)

    def test_gpu_and_publisher_source_binding(self):
        entry, spec = self.add_text_module()
        path = self.root / entry["provenance"]
        write(path, dict(spec, device="GPU", layered=True))
        entry.update(memoryGuidance="GPU", modelSpec=entry["title"] + " · GPU")
        write(self.catalog, self.document)
        prefix = "modelManagement.catalog." + entry["id"] + "."
        for locale in self.locales:
            doc = read(locale)
            for key in ("memory", "spec"):
                doc["strings"][prefix + key] = doc["strings"][prefix + key].replace("CPU", "GPU")
            write(locale, doc)
        line = next(line for line in generate(self.root)[INDEX].splitlines() if entry["revision"] in line)
        self.assertIn('device: "GPU"', line)
        self.assertIn("layered: true", line)
        disclosure = entry["acquisitionDisclosure"]
        source = disclosure["components"][0]["sources"][0]
        for obj, key, wrong, reason in (
                (source, "revision", "f"*40, "module source mismatch"),
                (source, "url", source["url"].replace("Example/", "Other/"), "module source mismatch"),
                (disclosure, "commercialUse", "permittedWithConditions", "inconsistent license"),
                (disclosure, "checkedAt", "2026-02-29", "invalid checkedAt"),
                (entry, "revision", self.document["entries"][0]["revision"], "ambiguous text revision")):
            with self.subTest(key=key):
                previous = obj[key]
                obj[key] = wrong
                write(self.catalog, self.document)
                with self.assertRaisesRegex(ValueError, reason):
                    generate(self.root)
                obj[key] = previous
