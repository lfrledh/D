"""R4 cases 11–12. Read only a reconstructed 21-entry study tree, never its weights."""
import hashlib
import json
import runpy
import sys
import tempfile
from pathlib import Path


def exercise(folder, root, working, compiler):
    languages = [
        compiler["read"](root / "Packages/UI/Sources/UI/Resources/Localization" / lang)["strings"]
        for lang in ("en.json", "zh-Hans.json")
    ]
    frozen = compiler["read"](root / "ModelNodes/Text/compatibility-725fcff.json")
    frozen["processors"] = {}
    node_path = working / "ModelNodes/Text/coder/node.json"
    node_path.parent.mkdir(parents=True)
    # The extra readme evidence is required by check_sources. No whole-tree or weight copies.
    for name in (
        "config.json", "model.safetensors.index.json", "README.md",
        "upstream-50cd33dcab1f7b9d206d4691df527a419cfddadd0c4648b8d9bffd5a1b7a032d",
    ):
        (node_path.parent / name).write_bytes((folder / name).read_bytes())
    config = node_path.with_name("config.json")
    original = config.read_bytes()
    source = compiler["RESOURCES"] / "text-model-coder.json"
    manifest_path = working / source
    manifest_path.parent.mkdir(parents=True)
    for case, expected in [
        ("valid", None),
        ("reserved", "reserved file"),
        ("second-shard", "missing, mixed or unordered shards"),
        ("size", "parameter scale mismatch"),
        ("claim", "previouslyVerified"),
        ("source", "invalid weights source"),
        ("config", "config.json checksum"),
        ("valid-again", None),
    ]:
        node = compiler["read"](folder / "node.json")
        data = (root / source).read_bytes()
        manifest = json.loads(data)
        config.write_bytes(original)
        if case == "reserved":
            manifest["files"][0]["name"] = ".DOWNLOAD.lock"
        elif case == "second-shard":
            weight = next(f for f in manifest["files"] if f["name"] == "model.safetensors")
            weight["name"] = "model-00001-of-00002.safetensors"
        elif case == "size":
            node["sizeTag"] = "72B"
            node["scale"]["billions"] = "72"
            for k in ("title", "displayTitle"):
                node[k] = node[k].replace("0.5B", "72B")
        elif case == "claim":
            node["previouslyVerified"] = True
        elif case == "source":
            node["acquisitionDisclosure"]["components"][0]["sources"][0]["revision"] = "f" * 40
        elif case == "config":
            config.write_bytes(original.replace(b"896", b"898", 1))
        if case in ("reserved", "second-shard"):
            data = json.dumps(manifest).encode()
            node["manifestSHA256"] = hashlib.sha256(data).hexdigest()
        manifest_path.write_bytes(data)
        node_path.write_text(json.dumps(node), encoding="utf-8")
        try:
            _, entry, _, _ = compiler["definition"](working, node_path, languages, frozen)
        except ValueError as exc:
            if expected is None or expected not in str(exc):
                raise
            print(case, "rejected", exc)
        else:
            if expected or entry["revision"] != "6b16732e5af5cd9bd600186ad59fa618867ef7a4":
                raise AssertionError(case)
            print(case, "accepted", entry["revision"])


if __name__ == "__main__":
    study = Path(sys.argv[1]).resolve(strict=True)
    tools = runpy.run_path("scripts/generate-text-nodes.py")
    with tempfile.TemporaryDirectory() as tmp:
        exercise(study / "ModelNodes/Text/coder", study, Path(tmp), tools)
