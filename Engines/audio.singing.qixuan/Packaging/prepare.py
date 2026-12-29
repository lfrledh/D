#!/usr/bin/env python3
"""Assemble the signed score provider from two sealed engine inputs and pinned wheels."""
import argparse
import hashlib
import importlib.util
import json
import subprocess
from pathlib import Path
import sys
import tempfile

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
AUDIO = ROOT / "Backends/Audio"
sys.path[:0] = [str(AUDIO / "Packaging"), str(ROOT / "Backends/Video/Packaging")]
import prepare_engine as core
import package_audio_app as signing
from prepare_external_video_engine import copy_file, verify_relocated_dependencies

SITE = "python/lib/python3.12/site-packages/"
BASE = set(("packaging networkx markupsafe huggingface_hub sympy mpmath jinja2 fsspec idna numpy pillow pyyaml "
            "charset_normalizer PIL requests certifi filelock tqdm torch torchgen functorch typing_extensions.py urllib3 yaml _yaml").split())
PITCH = set("onnxruntime flatbuffers google humanfriendly coloredlogs protobuf".split())
EXTRA = {"scipy"}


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


def collect(source, extra):
    files = {}
    for name, allowed in [("ACEMusicEngine", BASE), ("PitchEngine", PITCH)]:
        directory = source / (name + ".dengine")
        core._reject_symlink_ancestors(directory, "engine")
        manifest = directory / "engine.json"
        if manifest.is_symlink() or not manifest.is_file():
            raise ValueError("Missing engine index")
        for row in json.loads(manifest.read_bytes())["files"]:
            rel = row["path"]
            if rel.startswith(SITE):
                take = selected(rel[len(SITE):], allowed)
            else:
                take = allowed is BASE and rel.startswith(("python/", "native/"))
            if take:
                if rel in files or any(x in ("", ".", "..") for x in rel.split("/")):
                    raise ValueError("Ambiguous engine input")
                files[rel] = (directory / rel, row["sha256"])
    for src in extra.rglob("*"):
        rel = src.relative_to(extra).as_posix()
        if not selected(rel, EXTRA) or src.is_dir():
            continue
        core._reject_symlink_ancestors(src.parent, rel)
        if src.is_symlink() or not src.is_file() or SITE + rel in files:
            raise ValueError("Unsafe wheel file")
        files[SITE + rel] = (src, core._sha256(src))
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
    out = core._absolute_output(str(output))
    source = core._absolute_directory(str(source), "verified engines")
    extra = core._absolute_directory(str(extra), "ABI-matched site-packages")
    core._reject_overlap(out, [ROOT, source, extra])
    files = collect(source, extra)
    lock = json.loads((HERE / "runtime-inputs.json").read_bytes())
    if fingerprint(files) != lock["sha256"] or len(files) != lock["count"]:
        raise ValueError("Runtime inputs changed, review provenance before updating pins")
    with tempfile.TemporaryDirectory(dir=out.parent) as work:
        d = Path(work) / "SingingEngine.dengine"
        d.mkdir()
        for rel, (src, sha) in sorted(files.items()):
            core._reject_symlink_ancestors(src.parent, rel)
            copy_file(src, d / rel)
            if core._sha256(d / rel) != sha:
                raise ValueError("Runtime input changed: " + rel)
            if extra in src.parents:
                remove_build_search_paths(d / rel)
        vendor = AUDIO / "SingingVendor"
        core._reject_symlink_ancestors(vendor, "vendor")
        core._validate_tree(vendor, "vendor")
        core._copy_tree(vendor, d / "SingingVendor")
        entry = HERE.parent / "Python" / "d_singing_app.py"
        core._reject_symlink_ancestors(entry.parent, "entry")
        copy_file(entry, d / "provider" / entry.name)
        for name in ("d_audio_access", "d_audio_contract", "d_singing_render",
                     "d_singing_prepare", "d_singing_qixuan", "d_singing_timing"):
            core._reject_symlink_ancestors(AUDIO / "Python", name)
            copy_file(AUDIO / "Python" / (name + ".py"), d / "provider" / (name + ".py"))
        for name in ("qixuan-bigvgan-profile-v1.json", "qixuan-bigvgan-mps-fp32-profile-v1.json"):
            core._reject_symlink_ancestors(AUDIO / "Fixtures/Singing", name)
            copy_file(AUDIO / "Fixtures/Singing" / name, d / "model-manifests" / name)
        core._validate_tree(d, "engine")
        verify_relocated_dependencies(d)
        m = core._manifest(d)
        m.update(kind="d-singing-engine", providerScript="provider/d_singing_app.py", vendorDirectory="SingingVendor")
        (d / "engine.json").write_text(json.dumps(m, sort_keys=True, separators=(",", ":")) + "\n")
        spec = importlib.util.spec_from_file_location("signed_resources", ROOT / "scripts/prepare-development-resources.py")
        resources = importlib.util.module_from_spec(spec)
        sys.modules[spec.name] = resources
        spec.loader.exec_module(resources)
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
