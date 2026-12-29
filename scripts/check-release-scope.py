#!/usr/bin/env python3
"""Fail closed on executable development adapters, prototype operations or payloads.

The immutable source indexes also contain unoffered descriptions. Shipping
projection is tested in Swift. This independently checks the built Mach-O(s).
"""
import json
from pathlib import Path
import plistlib
import re
import sys

ROOT = Path(__file__).resolve().parents[1]
EXTENSION_PROGRAMS = {
    "d.image.addText", "d.image.foreground", "d.image.layer", "d.audio.transcribe", "d.image.superResolution",
    "d.video.superResolution", "d.video.trim", "d.video.join", "d.video.score"
}


def verify(bundle):
    contents = bundle / "Contents"
    info = plistlib.loads((contents / "Info.plist").read_bytes())
    if info.get("DBuildConfiguration") != "Release":
        raise ValueError("expected ordinary Release")
    resources = contents / "Resources"
    native, = resources.rglob("engine-catalog.json")
    workbench, = resources.rglob("declared-engine-index.json")
    index = json.loads(native.read_bytes())
    if index != json.loads(workbench.read_bytes()):
        raise ValueError("inconsistent bundled indexes")
    excluded = {e["id"] for e in index["engines"] if e.get("developmentOnly")}
    models = {m["id"] for m in index["models"] if m["engine"]["id"] in excluded}
    frozen, = resources.rglob("release-model-catalog.json")
    if {m["id"] for m in json.loads(frozen.read_bytes())["entries"]} & models:
        raise ValueError("experimental entry in frozen release catalog")
    # Only a separate 1.1 test package may expose the creative programs.
    # A normal 1.0 build retains the previous deny-list, including the new layer node.
    trial = (info.get("DDeliveryChannel") == "local-preview" and
             re.fullmatch(r"first-test\.D\.preview\.extqav[0-9a-f]{8}", info.get("CFBundleIdentifier", "")))
    if trial and not info["CFBundleIdentifier"].endswith(info["DSourceCommit"][:8]):
        raise ValueError("extension preview identity does not match source")
    selected = set()
    for model in index["models"]:
        if "extensionTrial" not in model:
            continue
        engine = model["engine"]["id"]
        if (engine not in excluded or model["extensionTrial"] is not True or model.get("offered") is not False
                or model.get("commandOnly") or model.get("preparation") != []
                or not any(e["id"] == engine and e.get("mode") == "native" for e in index["engines"])):
            raise ValueError("ineligible native trial declaration")
        if trial:
            selected.add(engine)
    if trial and not selected:
        raise ValueError("no selected extension engine")
    required, compiled = set(), set()
    forbidden = set() if trial else set(EXTENSION_PROGRAMS)
    found = set()
    for engine in excluded:
        sources = ROOT / "Engines" / engine / "Sources"
        deployment, = sources.glob("*Deployment.swift")
        source = deployment.read_text()
        name, = re.findall(r"^extension (\w+): EngineFactory \{", source, re.M)
        if engine in selected:
            required.add(name)
        else:
            forbidden.update([name, "DAdapter" + deployment.name[:-len("Deployment.swift")]])
        directories = set(re.findall(r'(?:\.init|EnginePackageLayout)\(\s*directory:\s*"([^"]+\.dengine)"', source))
        recipe = sources.parent / "process.json"
        if recipe.exists() or recipe.is_symlink():
            if recipe.is_symlink() or directories != {name + ".dengine"} or json.loads(
                    recipe.read_bytes()).get("factory") != name:
                raise ValueError("invalid experimental process package")
        for directory in directories:
            if any(resources.rglob(directory)):
                raise ValueError("unexpected runtime " + directory)
    binaries = [contents / "MacOS" / info["CFBundleExecutable"]]
    for framework in (contents / "Frameworks").glob("*.framework"):
        binary = framework / framework.stem
        if binary.is_file():
            binaries.append(binary)
    for path in binaries:
        data = path.read_bytes()
        compiled.update(name for name in required if name.encode() in data)
        found.update(name for name in EXTENSION_PROGRAMS if name.encode() in data)
        hits = [word for word in forbidden if word.encode() in data]
        if hits:
            raise ValueError(f"{path.name}: development operation or type in binary: {hits}")
    if compiled != required:
        raise ValueError(f"missing selected trial factories: {sorted(required - compiled)}")
    if trial and found != EXTENSION_PROGRAMS:
        raise ValueError(f"missing extension operations: {sorted(EXTENSION_PROGRAMS - found)}")
    print("Release scope", info["DSourceCommit"], len(binaries), "binaries checked",
          len(found), "extension operations, trial engines", sorted(selected), "excluded engines", sorted(excluded - selected))


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit("usage: check-release-scope.py /path/to/D.app")
    verify(Path(sys.argv[1]))
