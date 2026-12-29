#!/usr/bin/env python3
"""Assemble isolated trial process providers from sealed runtime inventories."""
import argparse
import hashlib
import importlib.util
import json
import subprocess
from pathlib import Path
import sys
import tempfile

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
AUDIO = ROOT / "Backends/Audio"
sys.path[:0] = [str(AUDIO / "Packaging"), str(ROOT / "Backends/Video/Packaging")]
import prepare_engine as core
import package_audio_app as signing
from prepare_external_video_engine import copy_file, verify_relocated_dependencies

SITE = "python/lib/python3.12/site-packages/"
def selected(rel, packages):
    path = Path(rel)
    if path.is_absolute() or ".." in path.parts or not path.parts or str(path) != rel:
        raise ValueError("Unsafe input location")
    if set(path.parts) & {"__pycache__", "test", "tests", "benchmarks"}:
        return False
    if rel.startswith(("torch/include/", "torch/share/")) or rel.endswith((".pyc", ".pth")):
        return False
    # scipy.optimize.fmin_l_bfgs_b does not use Sobol quasi-random sequences.
    if rel == "scipy/stats/_sobol_direction_numbers.npz":
        return False
    top = path.parts[0]
    return (top in packages or (top.endswith(".dist-info") and
        top.split("-")[0].lower() in {s.removesuffix(".py").lower() for s in packages}))


def collect(source, extra, recipe):
    files = {}
    def add(dst, src, sha=None):
        if dst in files or any(p in ("", ".", "..") for p in dst.split("/")):
            raise ValueError(dst)
        core._reject_symlink_ancestors(src.parent, dst)
        if src.is_symlink() or not src.is_file():
            raise ValueError(src)
        files[dst] = (src, core._sha256(src) if sha is None else sha)

    for name, packages in recipe["packages"].items():
        if not name.isalnum():
            raise ValueError(name)
        d = source / (name + "Engine.dengine")
        core._reject_symlink_ancestors(d, name)
        m = d / "engine.json"
        if m.is_symlink() or not m.is_file():
            raise ValueError(m)
        for row in json.loads(m.read_bytes())["files"]:
            p = row["path"]
            if p.startswith(SITE):
                if not selected(p[len(SITE):], set(packages)):
                    continue
            elif name != recipe["base"] or not p.startswith(("python/", "native/")):
                continue
            if p.startswith("python/lib/python3.12/lib-dynload/_tkinter."):
                continue
            add(p, d / p, row["sha256"])

    core._reject_symlink_ancestors(extra, "wheel")
    for f in extra.rglob("*"):
        p = f.relative_to(extra).as_posix()
        if f.is_symlink():
            raise ValueError(p)
        if f.is_dir() or not selected(p, {"mlx", "mlx_metal"}):
            continue
        if f.name in {"RECORD", "INSTALLER", "REQUESTED", "direct_url.json"}:
            continue
        if p.startswith(("mlx/include/", "mlx/share/", "mlx/lib/cmake/")):
            continue
        add(SITE + p, f)
    return files


def fingerprint(files):
    rows = sorted((path, sha) for path, (_, sha) in files.items())
    return hashlib.sha256(json.dumps(rows, ensure_ascii=True, separators=(",", ":")).encode()).hexdigest()


def remove_build_search_paths(target):
    # Keep wheel-relative paths. Never import code from the machine that built
    # a wheel or widen dependency discovery beyond the sealed runtime inputs.
    if not signing._is_mach_o(target):
        return
    commands = subprocess.check_output(["/usr/bin/otool", "-l", target], text=True).splitlines()
    for i, command in enumerate(commands[:-2]):
        if command.strip() != "cmd LC_RPATH":
            continue
        path = commands[i + 2].strip().split("path ", 1)[1].split(" (offset", 1)[0]
        if path.startswith("/") and not path.startswith(("/System/Library/", "/usr/lib/")):
            subprocess.run(["/usr/bin/install_name_tool", "-delete_rpath", path, target], check=True)


def prepare(source, extra, output, identity, team):
    import importlib.util
    spec = importlib.util.spec_from_file_location("signed_resources", ROOT / "scripts/prepare-development-resources.py")
    resources = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = resources
    spec.loader.exec_module(resources)
    out = core._absolute_output(str(output))
    key, recipe, model_id = resources.trial_processes(ROOT)[out.name]
    package = ROOT / "Engines" / key
    source = core._absolute_directory(str(source), "verified engines")
    extra = core._absolute_directory(str(extra), "ABI-matched site-packages")
    core._reject_overlap(out, [ROOT, source, extra])
    pin = package / "Packaging" / "runtime-inputs.json"
    core._reject_symlink_ancestors(pin.parent, "package")
    if pin.is_symlink():
        raise ValueError("linked runtime lock")
    lock = json.loads(pin.read_bytes())
    files = collect(source, extra, lock)
    if fingerprint(files) != lock["sha256"] or len(files) != lock["count"]:
        raise ValueError("Runtime inputs changed, check origin and pins")
    with tempfile.TemporaryDirectory(dir=out.parent) as work:
        d = Path(work) / out.name
        d.mkdir()
        for rel, (src, sha) in sorted(files.items()):
            core._reject_symlink_ancestors(src.parent, rel)
            copy_file(src, d / rel)
            if core._sha256(d / rel) != sha:
                raise ValueError("Runtime input changed: " + rel)
            if extra in src.parents:
                remove_build_search_paths(d / rel)
        subprocess.run(["/usr/bin/install_name_tool", "-change",
                        "@rpath/libjaccl.dylib", "@loader_path/libjaccl.dylib",
                        str(d / SITE / "mlx/lib/libmlx.dylib")], check=True)
        for rel in [recipe["script"], *recipe["dependencies"], "provider/d_audio_access.py"]:
            path = rel.removeprefix("provider/")
            sources = [AUDIO / "Python" / path, *(ROOT / "Engines").glob("*/Python/" + path)]
            origin, = [p for p in sources if p.exists() or p.is_symlink()]
            core._reject_symlink_ancestors(origin.parent, rel)
            if rel == recipe["script"] and origin != package / "Python" / path:
                raise ValueError("Wrong provider entry")
            copy_file(origin, d / rel)
        copy_file(ROOT / "Models" / model_id / "model.json", d / "model.json")
        for name in ("LICENSE", "SOURCE"):
            if (package / name).exists():
                copy_file(package / name, d / name)
        core._validate_tree(d, "engine")
        verify_relocated_dependencies(d)
        m = core._manifest(d)
        m.update(kind=recipe["kind"], providerScript=recipe["script"], vendorDirectory="provider")
        (d / "engine.json").write_text(json.dumps(m, sort_keys=True, separators=(",", ":")) + "\n")
        resources.check_zero_weights(d)
        resources.check_media_payload(d)
        signing._sign_engine(d, identity, team)
        resources.inspect_engine(d, d.name)
        resources.check_helper_sandboxes(d)
        core._publish_exclusive(d, out)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    for name in ("source", "extra", "output", "identity", "team"):
        parser.add_argument("--" + name, required=True)
    prepare(**vars(parser.parse_args()))
