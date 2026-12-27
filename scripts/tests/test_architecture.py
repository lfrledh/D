"""Counterexamples for the workbench architecture gate."""
from pathlib import Path
import runpy
import tempfile
import unittest

CHECK = runpy.run_path(str(Path(__file__).resolve().parents[1] / "check-architecture.py"))


class ArchitectureTest(unittest.TestCase):
    def test_direction_size_and_test_only_members_are_independent(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            for target in ["D", "Sources", "Packages/UI/Sources/DWorkbench/A", "Packages/UI/Sources/DWorkbench/B",
                           "Packages/UI/Sources/UI/Views/A", "Packages/UI/Sources/UI/Views/B",
                           "Backends/MLX/Sources", "DTests", "Tests", "Packages/UI/Tests", "Backends/MLX/Tests"]:
                (root / target).mkdir(parents=True)
            for module in ["DWorkbench", "UI/Views"]:
                base = root / "Packages/UI/Sources" / module
                (base / "A/Left.swift").write_text("struct Left { var item: Right }\n")
                (base / "B/Right.swift").write_text("struct Right {}\n")
            large = root / "D/Long.swift"
            large.write_text("\n" * 1501)
            (root / "Tests/Only.swift").write_text("func testRead() { service.read() }")
            before = CHECK["measure"](root)
            for module in ["DWorkbench", "UI/Views"]:
                (root / "Packages/UI/Sources" / module / "B/Right.swift").write_text("struct Right { var item: Left }\n")
            (root / "Sources/Actions.swift").write_text("public func read() {}")
            large.write_text("\n" * 1502)
            (root / "D/New.swift").write_text("\n" * 1501)
            after = CHECK["measure"](root)
            self.assertEqual(after["testOnly"], 1)
            self.assertEqual(after["pairs"], {"DWorkbench": 1, "UI": 1})
            self.assertEqual(len(list(CHECK["regressions"](after, before))), 5)
            self.assertFalse(list(CHECK["regressions"](before, after)))
            (root / "D/Use.swift").write_text("service.read()")
            self.assertEqual(CHECK["measure"](root)["testOnly"], 0)
