"""Reproduce and check only the frozen R4 audit. Never grades R5 product changes."""
import difflib
import os
from pathlib import Path
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
PIN = "b7c7857b2ca293b632582ba3994bc3fe817eaf5c"


def verify(text):
    expected = (HERE / "baseline.expected").read_text(encoding="utf-8").splitlines()
    actual = [s.rstrip() for s in text.splitlines()]
    if actual != expected:
        delta = difflib.unified_diff(expected, actual, "baseline.expected", "observed", lineterm="")
        sys.exit("R4 baseline differs. Inspect the first divergent check.\n" + "\n".join(delta))


def main():
    if sys.version_info < (3, 12) or not __debug__ or os.environ.get("PYTHONOPTIMIZE"):
        sys.exit("Use Python 3.12+ with assertions enabled.")
    base = Path(os.environ.get("D_TEST_TEMP_DIR", ""))
    if not base.is_absolute() or not base.is_dir():
        sys.exit("Set D_TEST_TEMP_DIR to an existing absolute, writable, dedicated test directory.")
    if any(os.environ.get(k) for k in ("GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE",
                                       "GIT_COMMON_DIR", "GIT_OBJECT_DIRECTORY")):
        sys.exit("Run from a normal D checkout without repository or index overrides.")
    if Path(subprocess.check_output(["git", "rev-parse", "--show-toplevel"], text=True).strip()).resolve() != Path.cwd():
        sys.exit("Run from the root of the D working tree.")
    subprocess.run(["git", "cat-file", "-e", PIN + "^{commit}"], check=True)
    with tempfile.TemporaryDirectory(dir=base.resolve(), prefix="r4-comparison-") as folder:
        env = dict(os.environ, TMPDIR=folder, TEMP=folder, TMP=folder,
                   PYTHONDONTWRITEBYTECODE="1", PYTHONNOUSERSITE="1")
        env.pop("PYTHONPATH", None)
        result = subprocess.run([sys.executable, "-B", str(HERE / "replay.py")],
                                text=True, stdout=subprocess.PIPE, env=env)
        print(result.stdout, end="")
        result.check_returncode()
        verify(result.stdout)
    print("R4 reference only: probes, catalog digests and failing method names match. R5 untested.")


if __name__ == "__main__":
    main()
