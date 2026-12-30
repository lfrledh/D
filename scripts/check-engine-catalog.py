#!/usr/bin/env python3
"""Rebuild the data-only index and verify it with the production Swift schema."""
from __future__ import annotations

import argparse
import json
import os
import re
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
INDEX = Path("Packages/UI/Sources/DWorkbench/Models/Resources/declared-engine-index.json")
NATIVE = Path("Backends/MLX/Sources/DMLXBackend/Resources/engine-catalog.json")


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


def verify_compilation_roots(root):
    package = root / "Backends/MLX"
    for alias, source in [("EnginePackages", "Engines"), ("Registry", "Engines/_host/Registry")]:
        target = root / source
        link = package / alias
        if (not link.is_symlink() or os.readlink(link) != "../../" + source
                or not target.is_dir() or target.resolve() != root.resolve() / source
                or link.resolve(strict=True) != target.resolve()):
            raise ValueError("incorrect engine compilation root: " + alias)



PROCESS_HEADER = "// Generated from process.json by scripts/check-engine-catalog.py. Do not edit.\n"


def process_binding(engine, recipe, models):
    """No executable data from installations, projects or model downloads."""
    def require(ok):
        if not ok:
            raise ValueError("invalid signed audio process: " + engine["id"])

    def identifier(value):
        require(isinstance(value, str) and re.fullmatch(r"[A-Za-z][A-Za-z0-9_]*", value))
        return json.dumps(value)

    def positive(n):
        require(type(n) is int and 0 < n <= (1 << 63) - 1)
        return n

    require(engine["mode"] == "subprocess" and not engine["converters"] and engine["version"] == 1)
    require(re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9_.-]+", engine["id"]))
    keys = {"factory", "kind", "script", "dependencies", "workspaceBytes", "configuration", "input"}
    require(isinstance(recipe, dict) and set(recipe) == keys)
    name, kind = recipe["factory"], identifier(recipe["kind"])
    require(isinstance(name, str) and re.fullmatch(r"[A-Z][A-Za-z0-9]+", name))
    deps = recipe["dependencies"]
    require(isinstance(deps, list))
    paths = [recipe["script"], *deps]
    for path in paths:
        require(isinstance(path, str) and re.fullmatch(r"provider/(?:[a-zA-Z0-9_]+/)*[a-zA-Z0-9_]+\.py", path))
    require(len(paths) == len(set(path.lower() for path in paths)))
    workspace = positive(recipe["workspaceBytes"])
    config = recipe["configuration"]
    require(isinstance(config, dict))
    fields = ", ".join(f"{identifier(key)}: .int({positive(val)})" for key, val in sorted(config.items())) or ":"
    input_spec = recipe["input"]
    if engine["tasks"] == ["speech.generate"]:
        require(input_spec == {"text": True} and input_spec["text"] is True)
        projection = ".text"
    else:
        require(engine["tasks"] == ["music.generate"])
        require(isinstance(input_spec, dict) and set(input_spec) == {"maxPromptBytes", "maxSeconds", "allowed"})
        limit = positive(input_spec["maxPromptBytes"])
        duration = positive(input_spec["maxSeconds"])
        choices = input_spec["allowed"]
        require(isinstance(choices, dict) and choices and duration <= ((1 << 63) - 1) // 192000)
        bounds = []
        for key, values in sorted(choices.items()):
            require(isinstance(values, list) and values)
            options = ", ".join(identifier(v) for v in values)
            require(len(set(values)) == len(values))
            bounds.append(f"{identifier(key)}: [{options}]")
        projection = (f".conditioned(maximumBytes: {limit}, seconds: {duration}, "
                      + "allowed: [" + ", ".join(bounds) + "])")
    for model in models:
        if model["engine"]["id"] != engine["id"]:
            continue
        size = sum(file["size"] for file in model["files"])
        require(size > 0 and size + workspace < 1 << 64)
        require(model["residency"] == ["full"] and not model["preparation"])
        require(model["memory"] == {"baseBytes": size, "workspaceBytes": workspace})
        require(model["engine"]["config"] == config and [t["task"] for t in model["tasks"]] == engine["tasks"])
        task = model["tasks"][0]
        ports = task.get("inputs")
        expected = {"text"} if projection == ".text" else {"prompt", "sourceAudio"}
        require(isinstance(ports, dict) and set(ports) == expected)
        require(all(isinstance(v, dict) and set(v) == {"required"} and v["required"] is True
                    for v in ports.values()))
        output = task.get("output")
        require(isinstance(output, dict) and output.get("format") == "audio/wav")
        require(positive(output.get("channels")) in (1, 2)
                and 8000 <= positive(output.get("sampleRate")) <= 192000)
        if projection != ".text":
            require(config.get("maxSourceSeconds") == duration)
            parameters = {p["id"]: p for p in model["tasks"][0]["parameters"]}
            for key, values in choices.items():
                require(key in parameters and parameters[key].get("type") == "text"
                        and parameters[key].get("oneOf") == values)
    code = f'''import DCore
import DInference
import DMLXBackend

public enum {name} {{}}

extension {name}: EngineFactory {{
    private static let descriptor = BackendDescriptor(id: "{engine['id']}", version: "1", capabilities: [.audioGeneration])
    public static var engineID: String {{ descriptor.id }}
    private static let layout = EnginePackageLayout(
        directory: "{name}.dengine", kind: {kind}, script: "{paths[0]}",
        model: "model.json", vendor: "provider", dependencies: {json.dumps(deps)})
    public static var package: EnginePackageLayout? {{ layout }}

    public static func install(_ context: EngineLaunch) throws -> [EngineInstallation] {{
        try SignedAudioProcess.install(context, descriptor: descriptor, layout: layout,
            input: {projection},
            configuration: [{fields}], workspace: {workspace})
    }}
}}
'''
    if engine.get("developmentOnly"):
        condition = "DEBUG || D_EXTENSION_QA" if engine.get("signedTrialProcess") is True else "DEBUG"
        code = "#if " + condition + "\n" + code + "#endif\n"
    return name, PROCESS_HEADER + code


def bind_processes(root, catalog, generate=False):
    pending = []
    for engine in catalog["engines"]:
        package = root / "Engines" / engine["id"]
        sources, recipe = package / "Sources", package / "process.json"
        if package.is_symlink() or sources.is_symlink() or recipe.is_symlink():
            raise ValueError("linked deployment")
        if not recipe.exists():
            if any(read_source.is_file() and not read_source.is_symlink()
                   and read_source.read_text().startswith(PROCESS_HEADER)
                   for read_source in sources.glob("*Deployment.swift")):
                raise ValueError("missing signed process recipe")
            continue
        name, expected = process_binding(engine, read(recipe), catalog["models"])
        target = sources / (name + "Deployment.swift")
        if (target.is_symlink() or (target.exists() and (not target.is_file()
                or target.stat().st_nlink != 1 or not target.read_text().startswith(PROCESS_HEADER)))
                or any(f != target for f in sources.glob("*Deployment.swift"))):
            raise ValueError("refusing to overwrite unmanaged process registration")
        if not target.is_file() or target.read_text() != expected:
            if not generate:
                raise ValueError("stale process registration: " + engine["id"])
            pending.append((target, expected))
    for target, code in pending:
        target.parent.mkdir(exist_ok=True)
        target.write_text(code)


def trial_processes(root, catalog):
    return _signed_processes(root, catalog, trial=True)


def shipping_processes(root, catalog):
    return _signed_processes(root, catalog, trial=False)


def _signed_processes(root, catalog, *, trial):
    """The compiled channel and a sealed recipe must agree. Never trust an installation."""
    signed = {}
    for engine in catalog["engines"]:
        key = engine["id"]
        package = root / "Engines" / key
        path = package / "process.json"
        if trial:
            if "signedTrialProcess" not in engine:
                continue
            if engine["signedTrialProcess"] is not True or engine.get("developmentOnly") is not True:
                raise ValueError("invalid trial process")
        elif engine.get("developmentOnly") is True or not (path.exists() or path.is_symlink()):
            continue
        elif "signedTrialProcess" in engine:
            raise ValueError("trial marker on shipping process")
        if (engine.get("mode") != "subprocess" or engine.get("converters") != {}
                or path.resolve() != path or not path.is_file()):
            raise ValueError("invalid signed process")
        models = [m for m in catalog["models"] if m["engine"]["id"] == key]
        expected_offer = not trial
        if (len(models) != 1 or models[0].get("offered") is not expected_offer
                or models[0].get("extensionTrial") is not (True if trial else None)
                or models[0].get("commandOnly") or models[0].get("preparation") != []):
            raise ValueError("invalid signed process declaration")
        recipe = read(path)
        factory, source = process_binding(engine, recipe, catalog["models"])
        target = package / "Sources" / (factory + "Deployment.swift")
        if target.resolve() != target or target.read_text() != source:
            raise ValueError("missing or stale signed process registration")
        name = factory + ".dengine"
        if name.casefold() in {n.casefold() for n in signed}:
            raise ValueError("duplicate signed process factory")
        signed[name] = (key, recipe, models[0]["id"])
    return signed


def factory_source(root, catalog):
    """A direct reference per compiled entry point. No dynamic lookup in the app."""
    names, modules = [], []
    for entry in catalog["engines"]:
        sources = root / "Engines" / entry["id"] / "Sources"
        if sources.is_symlink():
            raise ValueError("linked entry point directory for " + entry["id"])
        files = list(sources.glob("*Deployment.swift"))
        if len(files) != 1 or files[0].is_symlink() or not files[0].is_file():
            raise ValueError("missing compiled factory for " + entry["id"])
        found = re.findall(r"^extension ([A-Z][A-Za-z0-9_]*): EngineFactory \{$", files[0].read_text(), re.M)
        if len(found) != 1 or found[0] in names:
            raise ValueError("ambiguous factory for " + entry["id"])
        module = "DAdapter" + files[0].name.removesuffix("Deployment.swift")
        if not re.fullmatch(r"DAdapter[A-Z][A-Za-z0-9_]+", module) or module in modules:
            raise ValueError("ambiguous module for " + entry["id"])
        modules.append(module)
        names.extend(found)
    shipping, experiments, trials = [], [], []
    selected = set()
    trial_packages = trial_processes(root, catalog)
    installed = shipping_processes(root, catalog)
    if {n.casefold() for n in installed} & {n.casefold() for n in trial_packages}:
        raise ValueError("duplicate signed package across channels")
    private = {key for key, _, _ in trial_packages.values()}
    for model in catalog.get("models", []):
        if "extensionTrial" not in model:
            continue
        engine = next((e for e in catalog["engines"] if e["id"] == model["engine"]["id"]), None)
        shared = engine and engine.get("mode") == "native" and any(
            sibling["engine"]["id"] == engine["id"] and sibling.get("offered") is True and
            sibling.get("id") != model.get("id") for sibling in catalog["models"])
        if (not engine or (engine.get("developmentOnly") is not True and not shared)
                or (engine.get("mode") != "native" and engine["id"] not in private)
                or model.get("extensionTrial") is not True or model.get("offered") is not False
                or model.get("commandOnly") or model.get("preparation") != []):
            raise ValueError("invalid trial registration")
        if engine.get("developmentOnly"):
            selected.add(engine["id"])
    for engine, module, name in zip(catalog["engines"], modules, names):
        if engine["id"] in selected:
            trials.append((module, name))
        group = experiments if engine.get("developmentOnly") else shipping
        group.append((module, name))

    def imports(group):
        return "".join(f"import {module}\n" for module, _ in group)

    def body(group):
        return "".join(f"        {name}.self,\n" for _, name in group)

    result = "// Generated by scripts/check-engine-catalog.py. Do not edit.\nimport DMLXBackend\n"
    result += imports(shipping)
    if experiments:
        result += "#if DEBUG\n" + imports(experiments)
        if trials:
            result += "#elseif D_EXTENSION_QA\n" + imports(trials)
        result += "#endif\n"
    result += "\nextension CompiledEngines {\n"
    result += "    static let implementations: [any EngineFactory.Type] = {\n"
    result += "        var factories: [any EngineFactory.Type] = [\n" + body(shipping) + "        ]\n"
    if experiments:
        result += "        #if DEBUG\n        factories += [\n" + body(experiments) + "        ]\n"
        if trials:
            result += "        #elseif D_EXTENSION_QA\n        factories += [\n" + body(trials) + "        ]\n"
        result += "        #endif\n"
    return result + "        return factories\n    }()\n}\n"


def inspection_source(root, catalog):
    types, values = [], []
    for entry in catalog["engines"]:
        directory = root / "Engines" / entry["id"] / "Inspection"
        if directory.is_symlink():
            raise ValueError("linked inspector")
        if not directory.exists():
            continue
        if any(item.is_symlink() or not item.is_file() for item in directory.iterdir()):
            raise ValueError("linked or nested inspector source")
        files = list(directory.glob("*Inspection.swift"))
        if len(files) != 1 or files[0].is_symlink() or not files[0].is_file():
            raise ValueError("missing or ambiguous inspector for " + entry["id"])
        name = files[0].stem
        if not re.fullmatch(r"[A-Z][a-zA-Z0-9_]*", name) or name in types:
            raise ValueError("duplicate or invalid inspector")
        if not re.fullmatch(r"[a-zA-Z0-9_.-]+", entry["id"]) or not entry["converters"]:
            raise ValueError("inspector without a converter")
        types.append(name)
        values.append(f'        ("{entry["id"]}", {name}.self),\n')
    return ("// Generated by scripts/check-engine-catalog.py. Do not edit.\nimport DCore\n"
            + "".join(f"import DFile{name}\n" for name in types)
            + "\npublic enum SignedInspections {\n"
            + "    public static let all: [(String, any ConversionInspection.Type)] = [\n"
            + "".join(values) + "    ]\n}\n")


def compile_check(output):
    sources = sorted((ROOT / "Sources/DInference").rglob("*.swift"))
    subprocess.run(["/usr/bin/xcrun", "--sdk", "macosx", "swiftc", "-swift-version", "6",
                    "-whole-module-optimization", "-Onone", "-parse-as-library",
                    "-module-cache-path", str(output.parent / "Modules"),
                    *(str(p) for p in sources), str(ROOT / "scripts/engine-catalog.swift"), "-o", str(output)],
                   env={**os.environ, "TMPDIR": str(output.parent)}, check=True)


def validate(payload, executable):
    encoded = json.dumps(payload, sort_keys=True, ensure_ascii=False, allow_nan=False).encode()
    subprocess.run([str(executable)], input=encoded, check=True)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--generate", action="store_true")
    args = parser.parse_args()
    verify_compilation_roots(ROOT)
    payload = collect(ROOT)
    if any(payload["catalog"].values()):
        # Keep ephemeral compiler files in the target's Xcode TEMP_DIR.
        # DERIVED_FILE_DIR is reserved for declared outputs, not scratch space.
        scratch = os.environ.get("D_CATALOG_SCRATCH")
        if scratch:
            Path(scratch).mkdir(exist_ok=True)
        with tempfile.TemporaryDirectory(dir=scratch) as folder:
            check = Path(folder) / "catalog-check"
            compile_check(check)
            validate(payload, check)
    # During S2, installed entries already have a presentation/operation in the
    # release catalog. Join on immutable facts, never register duplicate nodes.
    release = read((ROOT / INDEX).with_name("release-model-catalog.json"))
    by_id = {e["id"]: e for e in release["entries"]}
    # Until the last pre-declaration manifests retire, withdrawal must agree
    # across the signed index and every existing image manifest.
    legacy = [read(p) for p in (ROOT / NATIVE.parent).glob("*-model.json")]
    for model in payload["catalog"]["models"]:
        for manifest in legacy:
            if (manifest["repository"], manifest["revision"]) == (model["repository"], model["revision"]):
                if model["offered"] is not manifest.get("offered", True):
                    raise ValueError("conflicting availability: " + model["id"])
        row = by_id.get(model["id"])
        if row is None:
            continue
        def exact(files):
            return sorted((f["path"], f["size"], f["sha256"], f.get("digestAlgorithm", "sha256"),
                          f.get("repository", f.get("sourceRepository")), f.get("revision", f.get("sourceRevision")))
                         for f in files)
        if (any(model[key] != row[key] for key in ("repository", "revision"))
                or exact(model["files"]) != exact(row["files"])):
            raise ValueError("UI and engine source mismatch: " + model["id"])
    inspections = inspection_source(ROOT, payload["catalog"])
    index_path = ROOT / "Engines/_host/InspectionIndex/Inspectors.generated.swift"
    if index_path.is_symlink() or index_path.parent.is_symlink():
        raise ValueError("invalid inspection registry destination")
    if args.generate:
        index_path.write_text(inspections)
    elif not index_path.is_file() or index_path.read_text() != inspections:
        raise SystemExit("Stale inspection registry. Run scripts/check-engine-catalog.py --generate.")
    bind_processes(ROOT, payload["catalog"], args.generate)
    source = factory_source(ROOT, payload["catalog"])
    target = ROOT / "Engines/_host/Registry/EngineIndex.generated.swift"
    if target.is_symlink():
        raise ValueError("invalid registry destination")
    if args.generate:
        target.write_text(source)
    elif not target.is_file() or target.read_text() != source:
        raise SystemExit("Stale compiled registry. Run scripts/check-engine-catalog.py --generate.")
    host = (ROOT / "Engines/_host/host.py").read_bytes()
    bundled = ROOT / NATIVE.parent / "d-engine-host.py"
    if args.generate:
        bundled.write_bytes(host)
    elif bundled.read_bytes() != host:
        raise SystemExit("Stale signed engine host")
    for path, data in [(INDEX, payload["catalog"]), (NATIVE, payload["catalog"])]:
        index = ROOT / path
        encoded = (json.dumps(data, indent=2, ensure_ascii=False, sort_keys=True) + "\n").encode()
        if index.is_symlink():
            raise ValueError("invalid catalog destination")
        if args.generate:
            index.write_bytes(encoded)
        elif index.read_bytes() != encoded:
            raise SystemExit(f"Stale {path}. Regenerate with scripts/check-engine-catalog.py --generate.")
    print("Engine declarations checked:", {key: len(rows) for key, rows in payload["catalog"].items()})


if __name__ == "__main__":
    main()
