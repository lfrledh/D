#!/usr/bin/env python3
"""Rebuild the data-only index and verify it with the production Swift schema."""
from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
INDEX = Path("Packages/UI/Sources/DWorkbench/Models/Resources/declared-engine-index.json")


def unique(items):
    result = {}
    for key, value in items:
        if key in result:
            raise ValueError(f"duplicate key {key}")
        result[key] = value
    return result


def read(path):
    if path.is_symlink() or not path.is_file():
        raise ValueError(f"expected regular file {path}")
    return json.loads(path.read_bytes(), object_pairs_hook=unique)


def collect(root):
    catalog = {}
    for folder, key, filename in [("Engines", "engines", "engine.json"), ("Models", "models", "model.json")]:
        rows = []
        for package in sorted((root / folder).iterdir()):
            if package.is_symlink():
                raise ValueError(f"symlink in {folder}")
            if not package.is_dir() or (folder == "Engines" and package.name == "_host"):
                continue
            declaration = read(package / filename)
            if declaration["id"] != package.name:
                raise ValueError(f"identity mismatch in {package.name}")
            if folder == "Models":
                for name in ("LICENSE", "SOURCE"):
                    doc = package / name
                    if doc.is_symlink() or not doc.is_file() or not doc.read_bytes().strip():
                        raise ValueError(f"missing {name} for {package.name}")
            rows.append(declaration)
        catalog[key] = rows
    localization = root / "Packages/UI/Sources/UI/Resources/Localization"
    keys = set.intersection(*(set(read(localization / name)["strings"]) for name in ("en.json", "zh-Hans.json")))
    return {"catalog": catalog, "keys": sorted(keys)}


def compile_check(output):
    sources = sorted((ROOT / "Sources/DInference").glob("*.swift"))
    subprocess.run(["/usr/bin/xcrun", "--sdk", "macosx", "swiftc", "-swift-version", "6",
                    "-whole-module-optimization", "-Onone", "-parse-as-library",
                    "-module-cache-path", str(output.parent / "Modules"),
                    *(str(p) for p in sources), str(ROOT / "scripts/engine-catalog.swift"), "-o", str(output)],
                   check=True)


def validate(payload, executable):
    encoded = json.dumps(payload, sort_keys=True, ensure_ascii=False, allow_nan=False).encode()
    subprocess.run([str(executable)], input=encoded, check=True)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--generate", action="store_true")
    args = parser.parse_args()
    payload = collect(ROOT)
    if any(payload["catalog"].values()):
        with tempfile.TemporaryDirectory(dir=os.environ.get("DERIVED_FILE_DIR")) as folder:
            check = Path(folder) / "catalog-check"
            compile_check(check)
            validate(payload, check)
    index = ROOT / INDEX
    encoded = (json.dumps(payload["catalog"], indent=2, ensure_ascii=False, sort_keys=True) + "\n").encode()
    if index.is_symlink():
        raise ValueError("invalid catalog destination")
    if args.generate:
        index.write_bytes(encoded)
    elif index.read_bytes() != encoded:
        raise SystemExit("Stale engine catalog. Regenerate with scripts/check-engine-catalog.py --generate.")
    print("Engine declarations checked:", {key: len(rows) for key, rows in payload["catalog"].items()})


if __name__ == "__main__":
    main()
