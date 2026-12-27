"""R5 post-fix check. Run at the checkout root with a separate D_TEST_TEMP_DIR."""
import gzip
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tarfile
import tempfile


AUDIT = Path("docs/investigations/D-1.0-NONVISUAL-R4")
CATALOG = Path("Packages/UI/Sources/DWorkbench/Models/Resources/release-model-catalog.json")
INPUTS = ("D/AppModelModules.swift", "ModelNodes", "scripts", "Backends/MLX/Sources/DMLXBackend",
          CATALOG.parent.parent, "Packages/UI/Sources/UI/Resources/Localization",
          "docs/investigations/D-1.0-NONVISUAL-R3", AUDIT)
SUITES = ("scripts.tests.test_text_nodes", "scripts.tests.test_model_materials",
          "scripts.tests.test_registered_backends", "scripts.tests.test_registered_text")


def run(*args, cwd=None, **kwargs):
    return subprocess.run(args, cwd=cwd, stdout=subprocess.PIPE, check=True, **kwargs).stdout


def apply_ink_strings(root, patch):
    # R5 appended recovery strings after R4's last key. Keep both sets,
    # requiring the exact audited hunk and the original key/value in each locale.
    assert hashlib.sha256(patch).hexdigest() == "31d69708b463f340261dbde29f879f6e5ad72dd5c7cb6beddf06e95f3534a67a"
    for locale in ("en", "zh-Hans"):
        path = Path("Packages/UI/Sources/UI/Resources/Localization") / (locale + ".json")
        hunk, = [p for p in patch.split(b"diff --git ") if p.startswith(b"a/" + bytes(path) + b" ")]
        additions = [line[1:] for line in hunk.splitlines() if line.startswith(b"+    ")]
        data = (root / path).read_bytes()
        assert len(additions) == 8 and data.count(additions[0]) == 1
        tail = b"\n  }\n}\n"
        assert data.endswith(tail)
        extra = b"\n".join(additions[1:])
        merged = data[:-len(tail)] + b",\n" + extra + tail
        def unique(items):
            assert len(dict(items)) == len(items)
            return dict(items)
        json.loads(merged, object_pairs_hook=unique)
        (root / path).write_bytes(merged)


def verify(root, count):
    def entries():
        rows = json.loads((root / CATALOG).read_bytes())["entries"]
        result = {row["id"]: row for row in rows}
        assert len(result) == len(rows), "Duplicate catalog identifier"
        return result

    def snapshot():
        return {p.relative_to(root): hashlib.sha256(p.read_bytes()).digest()
                for p in root.rglob("*") if p.is_file() and ".git" not in p.parts}

    def python(*args):
        subprocess.run([sys.executable, "-B", *args], check=True, cwd=root,
                       env=dict(os.environ, TMPDIR=str(root), D_TEST_TEMP_DIR=str(root)))

    original = entries()
    run("git", "init", "-q", cwd=root)
    for patch in ("coder", "chain22")[:count - 20]:
        material = gzip.decompress((root / AUDIT / (patch + ".patch.gz")).read_bytes())
        excludes = ["--exclude=*generated.swift", "--exclude=D/AppModelModules.swift"]
        if patch == "chain22":
            apply_ink_strings(root, material)
            excludes.extend("--exclude=Packages/UI/Sources/UI/Resources/Localization/" + name
                            for name in ("en.json", "zh-Hans.json"))
        run("git", "apply", *excludes, "--whitespace=nowarn", "-", input=material, cwd=root)
    expected = entries()
    assert len(expected) == count and all(expected[k] == v for k, v in original.items())
    generator = "scripts/generate-text-nodes.py"
    python(generator, "--write")
    assert expected == entries()
    first = snapshot()
    python(generator, "--review")
    python(generator, "--write")
    assert first == snapshot(), "Repeated generation changed files"
    print("Catalog", count, "SHA-256", hashlib.sha256((root / CATALOG).read_bytes()).hexdigest(), flush=True)
    python("-m", "unittest", "-v", *SUITES)
    assert expected == entries()


def main():
    if sys.version_info < (3, 12) or not __debug__ or os.environ.get("PYTHONOPTIMIZE"):
        sys.exit("Use Python 3.12+ with assertions enabled.")
    temp = Path(os.environ.get("D_TEST_TEMP_DIR", ""))
    if not temp.is_absolute() or not temp.is_dir() or temp.resolve().is_relative_to(Path.cwd()):
        sys.exit("Provide a dedicated test directory outside the working tree.")
    if any(os.environ.get(k) for k in ("GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE",
                                       "GIT_COMMON_DIR", "GIT_OBJECT_DIRECTORY")):
        sys.exit("Do not override Git repository paths.")
    if Path(run("git", "rev-parse", "--show-toplevel").decode().strip()).resolve() != Path.cwd():
        sys.exit("Run at the checkout root.")
    commit = run("git", "rev-parse", "HEAD").decode().strip()
    print("Testing committed inputs only", commit, flush=True)
    with tempfile.TemporaryDirectory(prefix="catalog-regression-", dir=temp) as staging:
        archive = Path(staging) / "inputs.tar"
        run("git", "archive", "-o", archive, commit, "--", *INPUTS)
        for count in (20, 21, 22):
            with tempfile.TemporaryDirectory(prefix=f"{count}-", dir=staging) as scratch:
                with tarfile.open(archive) as snapshot:
                    snapshot.extractall(scratch, filter="data")
                verify(Path(scratch), count)


if __name__ == "__main__":
    main()
