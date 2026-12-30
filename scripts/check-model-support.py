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
KEY_DIGEST = "dde7a3cd0bc38c0f9c41a90328d589ffd57f8501023e030d8f6927b8d5b3fc16"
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
    config = model["engine"]["config"]
    for profile in config.get("profiles", []):
        yield "profile." + profile
    if "profile" in config:
        yield "profile." + config["profile"]
    if model.get("assembly"):
        yield "assembly." + model["assembly"]
    for step in model["preparation"]:
        yield "prepare.{engine}.{converter}.v{version}.".format(**step) + step.get("residency", "all")


def command_for_feature(command, feature, deployment, invocation):
    """A registered developer command does not expose every App input."""
    if command != "d-infer --declaration":
        return command
    group, _, value = feature.partition(".")
    if group in ("input", "option"):
        return command if '"' + value + '"' in invocation else "—"
    if group == "executionProfile":
        options = re.search(r"\.image\(profiles:\s*\[([^]]+)\]", deployment)
        if not options or "." + value not in [x.strip() for x in options[1].split(",")]:
            return "—"
    if group in ("prepare", "assembly"):
        return "—"
    if group == "memory" and value != "full":
        return "—"
    return command


def inventory(root):
    index = read(root / INDEX / "declared-engine-index.json")
    models = unique(index["models"])
    engines = unique(index["engines"])
    release = unique(read(root / INDEX / "release-model-catalog.json")["entries"])
    compiled = (root / "Engines/_host/Registry/EngineIndex.generated.swift").read_text()
    package = (root / "Backends/MLX/Package.swift").read_text()
    invocation = (root / "Backends/MLX/Sources/DInferenceCLI/CommandInvocation.swift").read_text()
    manifest = re.sub(r"\s+", "", re.sub(r"//[^\n]*", "", package))
    required = ['.library(name:"DMLXBackend",targets:["DMLXBackend","DCompiledEngines"])',
                '.target(name:"DCompiledEngines",dependencies:[',
                ']+adapters,path:"Registry")', ']+sharedTargets+engineTargets+componentTests',
                'letsharedTargets:[Target]=trysharedLibraries.map', 'trysharedDependencies(for:$0.path)',
                'letadapters:[Target.Dependency]=engines.map{.target(name:$0.name)}']
    if not all(edge in manifest for edge in required):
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
        original = key in release
        for task in model["tasks"]:
            ui = "—"
            if model["offered"]:
                ui = release.get(key, {}).get("workflowProfileID") or "d.engine." + task["task"] + "." + key
            if task["task"] not in engines[implementation]["tasks"]:
                raise ValueError("missing task " + key)
            for feature in features(model, task):
                yield [key, model["display"]["precision"], task["task"], feature, str(path),
                       str(deployment.relative_to(root)), command_for_feature(command, feature, source, invocation), ui, str(int(model["offered"])), str(int(original))]


def digest(rows):
    keys = sorted("\t".join(r) for r in rows)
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
            if not datetime.date(2026, 12, 29) <= when <= datetime.date.today() or actual == row[:-1]:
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
