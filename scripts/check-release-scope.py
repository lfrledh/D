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
DEBUG_OPERATIONS = {
    "d.image.addText", "d.image.foreground", "d.audio.transcribe", "d.image.superResolution",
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
    forbidden = set(DEBUG_OPERATIONS)
    for engine in excluded:
        sources = ROOT / "Engines" / engine / "Sources"
        deployment, = sources.glob("*Deployment.swift")
        source = deployment.read_text()
        name, = re.findall(r"^extension (\w+): EngineFactory \{", source, re.M)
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
        hits = [word for word in forbidden if word.encode() in data]
        if hits:
            raise ValueError(f"{path.name}: development operation or type in binary: {hits}")
    print("Release scope", info["DSourceCommit"], len(binaries), "binaries checked",
          len(DEBUG_OPERATIONS), "development operations, excluded engines", sorted(excluded))


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit("usage: check-release-scope.py /path/to/D.app")
    verify(Path(sys.argv[1]))
