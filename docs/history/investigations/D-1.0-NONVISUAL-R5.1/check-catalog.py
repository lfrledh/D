"""Compare the R5 audit against a frozen revision or the current committed tree.

Only runs the historical Python probes and the 23-entry exercise. Rejection
reasons, CLI diagnostics, Swift decoding, and actual use need their own tests.
"""
import difflib
import io
import os
from pathlib import Path
import runpy
import subprocess as sp
import sys
import tarfile
import tempfile

HERE = Path(__file__).resolve().parent
R5 = Path("docs/investigations/D-1.0-NONVISUAL-R5")
PIN = "f8638b0c6378832be587cfe0fb96fcff16cb6b48"
POSITIVE = {"original-20", "cli original", "text-base", "image-base", "image-offered-in-module"}


def git(*args):
    return sp.check_output(["git", *args])


def statuses(lines):
    pairs = {}
    for line in lines:
        fields = line.split()
        index = 2 if fields[0] == "cli" else 1
        name, verdict = " ".join(fields[:index]), fields[index]
        if verdict not in ("ACCEPTED", "REJECTED") or name in pairs:
            sys.exit(f"Unexpected or duplicate probe: {line}")
        pairs[name] = verdict
    return pairs


def compare(baseline, output):
    saved = (HERE / "r5-extra.expected").read_text(encoding="utf-8").splitlines()
    lines = [line.rstrip() for line in output.splitlines()]
    if baseline:
        return list(difflib.unified_diff(saved, lines, "R5 audit", "replay", lineterm=""))
    observed, original = statuses(lines), statuses(saved)
    if not POSITIVE <= original.keys() or len(original) != 21:
        sys.exit("Unexpected R5 controls")
    expected = {k: "ACCEPTED" if k in POSITIVE else "REJECTED" for k in original}
    return [f"{key}: expected {expected.get(key)}, got {observed.get(key)}"
            for key in sorted(expected.keys() | observed.keys()) if expected.get(key) != observed.get(key)]


def main():
    if sys.argv[1:] not in (["baseline"], ["current"]):
        sys.exit("Usage: python3.12 -B check-catalog.py baseline|current")
    if sys.version_info < (3, 12) or not __debug__ or os.environ.get("PYTHONOPTIMIZE"):
        sys.exit("Python 3.12+ with assertions enabled is required.")
    if any(os.environ.get(k) for k in ("GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE",
                                       "GIT_COMMON_DIR", "GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES")):
        sys.exit("Do not override Git repository paths.")
    if Path(git("rev-parse", "--show-toplevel").decode().strip()).resolve() != Path.cwd():
        sys.exit("Run at the D checkout root.")
    scratch = Path(os.environ.get("D_TEST_TEMP_DIR", ""))
    if not scratch.is_absolute() or not scratch.is_dir() or scratch.resolve().is_relative_to(Path.cwd()):
        sys.exit("Set D_TEST_TEMP_DIR to an existing absolute dedicated directory outside the checkout.")
    baseline = sys.argv[1] == "baseline"
    revision = PIN if baseline else git("rev-parse", "--verify", "HEAD").decode().strip()
    print(f"{sys.argv[1]}: committed inputs only, {revision}", flush=True)
    helper = R5 / "verify-current.py"
    if git("show", f"{revision}:{helper}") != helper.read_bytes():
        sys.exit("R5 helper differs from the selected revision. Use an isolated checkout.")
    git("cat-file", "-e", "6a94adb75948f3790df9ec55b11df24c70af270f^{commit}")
    with tempfile.TemporaryDirectory(prefix="r51-", dir=scratch.resolve()) as folder:
        os.environ.update(TMPDIR=folder, TEMP=folder, TMP=folder, D_TEST_TEMP_DIR=folder,
                          PYTHONDONTWRITEBYTECODE="1", PYTHONNOUSERSITE="1")
        os.environ.pop("PYTHONPATH", None)
        probe = runpy.run_path(str(HERE / "independent-23.py"))
        assert probe["pin"] == PIN
        root = Path(folder) / "inputs"
        root.mkdir()
        data = git("archive", revision, "--", *probe["kit"]["INPUTS"], str(R5))
        with tarfile.open(fileobj=io.BytesIO(data)) as archive:
            archive.extractall(root, filter="data")
        result = sp.run([sys.executable, "-B", HERE / "r5-extra.py"], cwd=root,
                        stdout=sp.PIPE, text=True)
        print(result.stdout, end="", flush=True)
        result.check_returncode()
        differences = compare(baseline, result.stdout)
        merged = Path(folder) / "merged"
        merged.mkdir()
        probe["audit"](merged, revision=revision)
        if differences:
            sys.exit(f"{len(differences)} differences vs {sys.argv[1]} expectations\n" + "\n".join(differences))
    print("Reproduced R5 only. Known false acceptances are EXPECTED." if baseline else
          "Current probe statuses match. Check specific reasons and runtime behavior separately.")


if __name__ == "__main__":
    main()
