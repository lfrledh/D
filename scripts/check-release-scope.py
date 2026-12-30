#!/usr/bin/env python3
"""Fail closed on executable development adapters, prototype operations or payloads.

The immutable source indexes also contain unoffered descriptions. Shipping
projection is tested in Swift. This independently checks the built Mach-O(s).
"""
import json
from pathlib import Path
import plistlib
import re
import runpy
import sys

ROOT = Path(__file__).resolve().parents[1]
EXTENSION_PROGRAMS = {
    "d.image.addText", "d.image.foreground", "d.image.layer", "d.audio.transcribe", "d.image.superResolution",
    "d.video.superResolution", "d.video.trim", "d.video.join", "d.video.score"
}


def verify(bundle, *, store_commit=None):
    contents = bundle / "Contents"
    info = plistlib.loads((contents / "Info.plist").read_bytes())
    if store_commit is not None:
        preview = {"DDeliveryChannel", "DSourceCommit", "DDeliveryCommit", "DProductInputSHA256",
                   "DResourceManifestSHA256", "DBuildConfiguration"}
        if (preview.intersection(info) or not re.fullmatch("[0-9a-f]{40}", store_commit)
                or not info.get("CFBundleIdentifier")
                or info["CFBundleIdentifier"].startswith("first-test.D.preview.")):
            raise ValueError("store package contains preview identity or lacks provenance")
    elif info.get("DBuildConfiguration") != "Release" or info.get("DDeliveryChannel") == "store":
        raise ValueError("expected ordinary Release")
    resources = contents / "Resources"
    native, = resources.rglob("engine-catalog.json")
    workbench, = resources.rglob("declared-engine-index.json")
    index = json.loads(native.read_bytes())
    if index != json.loads(workbench.read_bytes()):
        raise ValueError("inconsistent bundled indexes")
    excluded = {e["id"] for e in index["engines"] if e.get("developmentOnly")}
    models = {m["id"] for m in index["models"] if m["engine"]["id"] in excluded or m.get("extensionTrial")}
    frozen, = resources.rglob("release-model-catalog.json")
    if {m["id"] for m in json.loads(frozen.read_bytes())["entries"]} & models:
        raise ValueError("experimental entry in frozen release catalog")
    # This is the 1.1 line. Built-in creative operations are present on every
    # channel. Only explicitly selected engines may enter the isolated preview.
    # See CreativeRegistrationTests for the actual registry, not just its strings.
    trial = (info.get("DDeliveryChannel") == "local-preview" and
             re.fullmatch(r"first-test\.D\.preview\.extqav[0-9a-f]{8}", info.get("CFBundleIdentifier", "")))
    if trial and not info["CFBundleIdentifier"].endswith(info["DSourceCommit"][:8]):
        raise ValueError("extension preview identity does not match source")
    selected = set()
    engines = {e["id"]: e for e in index["engines"]}
    if len(engines) != len(index["engines"]):
        raise ValueError("duplicate engine")
    signed = set()
    for key, e in engines.items():
        if "signedTrialProcess" not in e:
            continue
        if (e["signedTrialProcess"] is not True or e.get("developmentOnly") is not True
                or e.get("mode") != "subprocess" or e.get("converters") != {}):
            raise ValueError("invalid trial process")
        signed.add(key)
    approved = set()
    for model in index["models"]:
        if "extensionTrial" not in model:
            continue
        engine = model["engine"]["id"]
        shared = engines[engine].get("mode") == "native" and any(
            sibling["engine"]["id"] == engine and sibling.get("offered") is True and
            sibling.get("id") != model.get("id") for sibling in index["models"])
        if ((engine not in excluded and not shared) or model["extensionTrial"] is not True or model.get("offered") is not False
                or model.get("commandOnly") or model.get("preparation") != []
                or (engines[engine].get("mode") != "native" and engine not in signed)):
            raise ValueError("ineligible trial declaration")
        if engine in signed and engine in approved:
            raise ValueError("ambiguous trial process")
        approved.add(engine)
        if trial:
            selected.add(engine)
    if trial and not selected:
        raise ValueError("no selected extension engine")
    required, compiled = set(), set()
    forbidden = set()
    found = set()
    if signed - approved:
        raise ValueError("trial process without eligible model")
    claimed = set()
    installed = list(contents.rglob("*.dengine"))
    # The resource builder owns the conventional runtime list. Generated
    # packages must be claimed below, even after an engine is removed.
    core = runpy.run_path(str(Path(__file__).with_name("prepare-development-resources.py")))
    standard = core["ENGINE_CONTRACTS"]
    allowed = {resources / "Engines" / name for name in standard}
    for engine in engines:
        if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]*", engine):
            raise ValueError("invalid engine identifier")
        sources = ROOT / "Engines" / engine / "Sources"
        deployment, = sources.glob("*Deployment.swift")
        source = deployment.read_text()
        name, = re.findall(r"^extension (\w+): EngineFactory \{", source, re.M)
        shipping = engine not in excluded
        recipe = sources.parent / "process.json"
        if shipping:
            # A sibling engine can contain the same factory name as a suffix.
            # Check its generated module too. Runtime registration has its own test.
            required.update((name, "DAdapter" + deployment.name.removesuffix("Deployment.swift")))
            if not (recipe.exists() or recipe.is_symlink()):
                continue
        elif engine in selected:
            required.add(name)
        else:
            forbidden.update([name, "DAdapter" + deployment.name[:-len("Deployment.swift")]])
        directories = set(re.findall(r'(?:\.init|EnginePackageLayout)\(\s*directory:\s*"([^"]+\.dengine)"', source))
        if recipe.exists() or recipe.is_symlink():
            if recipe.is_symlink() or directories != {name + ".dengine"} or json.loads(
                    recipe.read_bytes()).get("factory") != name:
                raise ValueError("invalid experimental process package")
        if shipping or engine in signed:
            if (not recipe.is_file() or recipe.is_symlink() or name.casefold() in claimed
                    or f'BackendDescriptor(id: "{engine}",' not in source):
                raise ValueError("invalid signed trial factory")
            claimed.add(name.casefold())
        for directory in directories:
            matches = [p for p in installed if p.name.casefold() == directory.casefold()]
            if not shipping and (engine not in selected or engine not in signed):
                if matches:
                    raise ValueError("unexpected runtime " + directory)
                continue
            expected = resources / "Engines" / directory
            allowed.add(expected)
            if (matches != [expected] or not expected.is_dir()
                    or any(p.is_symlink() for p in (resources, expected.parent, expected))):
                raise ValueError("missing, moved or duplicated process runtime " + directory)
            models_for_process = [m["id"] for m in index["models"] if m["engine"]["id"] == engine]
            if len(models_for_process) != 1 or not re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9._-]*", models_for_process[0]):
                raise ValueError("missing or ambiguous process declaration")
            spec = json.loads(recipe.read_bytes())
            for rel in ["python/bin/python3", "model.json", "provider/d_audio_access.py",
                        spec["script"], *spec["dependencies"]]:
                path = expected / rel
                if (not path.is_file() or path.resolve() != expected.resolve() / rel
                        or not path.resolve().is_relative_to(expected.resolve())):
                    raise ValueError("missing or linked trial dependency " + rel)
            sources = core["_process_sources"](ROOT, engine, spec, models_for_process[0])
            for rel, source in sources.items():
                if (expected / rel).read_bytes() != source.read_bytes():
                    if rel == "model.json":
                        raise ValueError("stale embedded process declaration")
                    raise ValueError("stale process provider " + rel)
    if any(pkg not in allowed or pkg.is_symlink() or not pkg.is_dir() for pkg in installed):
        raise ValueError("unexpected or detached engine runtime")
    binaries = [contents / "MacOS" / info["CFBundleExecutable"]]
    for framework in (contents / "Frameworks").glob("*.framework"):
        binary = framework / framework.stem
        if binary.is_file():
            binaries.append(binary)
    for path in binaries:
        data = path.read_bytes()
        # Swift emits standalone, NUL-delimited module and type names.
        # A bare substring would accept FooEngine inside DAdapterFooEngine.
        compiled.update(name for name in required if b"\0" + name.encode() + b"\0" in data)
        found.update(name for name in EXTENSION_PROGRAMS if name.encode() in data)
        hits = [word for word in forbidden if word.encode() in data]
        if hits:
            raise ValueError(f"{path.name}: development operation or type in binary: {hits}")
    if compiled != required:
        raise ValueError(f"missing selected trial or shipping factories: {sorted(required - compiled)}")
    if found != EXTENSION_PROGRAMS:
        raise ValueError(f"missing extension operations: {sorted(EXTENSION_PROGRAMS - found)}")
    print("Release scope", store_commit or info["DSourceCommit"], len(binaries), "binaries checked",
          len(found), "extension operations, trial engines", sorted(selected), "excluded engines", sorted(excluded - selected))


if __name__ == "__main__":
    import argparse
    parser = argparse.ArgumentParser()
    parser.add_argument("bundle", type=Path)
    parser.add_argument("--store-commit")
    args = parser.parse_args()
    verify(args.bundle, store_commit=args.store_commit)
