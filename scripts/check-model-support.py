#!/usr/bin/env python3
"""Check the reviewed support floor separately from generated catalog consistency."""
import csv
import datetime
import hashlib
import json
from pathlib import Path
import re
import sys

ROOT = Path(__file__).resolve().parents[1]
FLOOR = Path("docs/model-support.tsv")
HEADER = ["model", "precision", "task", "feature", "declaration", "implementation", "cli", "ui",
          "offered", "original", "approvalDate"]
# No automatic update action. Removing a contract row requires a reviewed change.
KEY_DIGEST = "6f42c55b940e7914837a974eb0cd13020dd5ea70d562be7c2aa06c7f0b48cb62"
INDEX = Path("Packages/UI/Sources/DWorkbench/Models/Resources")


def read(path):
    return json.loads(path.read_bytes())


def unique(items):
    result = {}
    for item in items:
        if item["id"] in result:
            raise ValueError("duplicate " + item["id"])
        result[item["id"]] = item
    return result


def features(model, task):
    yield "execute"
    for port in task["inputs"]:
        yield "input." + port
    for route in model["residency"]:
        yield "memory." + route
    for param in task["parameters"]:
        yield "option." + param["id"]
        for value in param.get("oneOf", []):
            yield param["id"] + "." + str(value)
    for profile in model["engine"]["config"].get("profiles", []):
        yield "profile." + profile


def inventory(root):
    index = read(root / INDEX / "declared-engine-index.json")
    models = unique(index["models"])
    engines = unique(index["engines"])
    release = unique(read(root / INDEX / "release-model-catalog.json")["entries"])
    compiled = (root / "Engines/_host/Registry/EngineIndex.generated.swift").read_text()
    package = (root / "Backends/MLX/Package.swift").read_text()
    if "engineTargets" not in package or "DCompiledEngines" not in package:
        raise ValueError("missing compiled adapters")
    if release.keys() - models.keys():
        raise ValueError("missing release declaration")
    for key, model in sorted(models.items()):
        path = Path("Models") / key / "model.json"
        if read(root / path) != model:
            raise ValueError("stale declaration " + key)
        implementation = model["engine"]["id"]
        location = Path("Engines") / implementation
        if read(root / location / "engine.json") != engines[implementation]:
            raise ValueError("stale registration " + implementation)
        deployment, = (root / location / "Sources").glob("*Deployment.swift")
        source = deployment.read_text()
        name, = re.findall(r"^extension (\w+): EngineFactory \{", source, re.M)
        if name + ".self," not in compiled or "import DAdapter" + deployment.name[:-len("Deployment.swift")] not in compiled:
            raise ValueError("not compiled " + implementation)
        command = "—"
        if model.get("commandLine", model["offered"]):
            if re.search(r"extension " + name + r": DocumentCommandProvider\b", source):
                command = "d-infer --request-file"
            elif re.search(r"extension " + name + r": EngineCommandProvider\b", source):
                command = "d-infer --declaration"
        ui = "—"
        original = key in release
        if model["offered"]:
            ui = (release.get(key, {}).get("workflowProfileID") or "declaration")
        for task in model["tasks"]:
            if task["task"] not in engines[implementation]["tasks"]:
                raise ValueError("missing task " + key)
            for feature in features(model, task):
                yield [key, model["display"]["precision"], task["task"], feature, str(path),
                       str(deployment.relative_to(root)), command, ui, str(int(model["offered"])), str(int(original))]


def digest(rows):
    keys = sorted("\t".join(r[:10]) for r in rows)
    return hashlib.sha256("\n".join(keys).encode()).hexdigest()


def check(root):
    with (root / FLOOR).open(encoding="utf-8", newline="") as f:
        header, *rows = csv.reader(f, delimiter="\t")
    if header != HEADER or digest(rows) != KEY_DIGEST:
        raise ValueError("reviewed support list changed or row missing")
    remaining = {tuple(r[:4]): r for r in inventory(root)}
    for row in rows:
        if len(row) != len(HEADER):
            raise ValueError("invalid support row")
        old = tuple(row[:4])
        actual = remaining.pop(old, None)
        if row[-1] != "-":
            when = datetime.date.fromisoformat(row[-1])
            if when < datetime.date(2026, 12, 29) or actual == row[:-1]:
                raise ValueError("invalid or stale withdrawal " + str(old))
            continue
        if actual != row[:-1]:
            raise ValueError("missing or changed support " + str(old) + " " + str(actual))
    if remaining:
        raise ValueError("record new support for review " + str(next(iter(remaining))))
    print("Support checked:", len(rows), "rows,", len({r[0] for r in rows}), "declarations")


if __name__ == "__main__":
    try:
        check(ROOT)
    except (ValueError, KeyError, OSError, IndexError, TypeError) as exc:
        sys.exit("Model support: " + str(exc))
