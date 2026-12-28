"""Regression cases for registration-driven model-name checks."""
from pathlib import Path
import json
import runpy
import tempfile
import unittest


GATE = runpy.run_path(str(Path(__file__).resolve().parents[1] / "check-model-neutral.py"))


class ModelNeutralTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        for directory in GATE["PUBLIC"]:
            (self.root / directory).mkdir(parents=True)
        self.model = self.root / "Models/new-family-4/model.json"
        self.model.parent.mkdir(parents=True)
        self.model.write_text(json.dumps({
            "id": self.model.parent.name, "display": {"family": "NewFamily", "name": "Private Variant"}
        }))

    def test_names_come_from_signed_declarations_and_cover_generated_code(self):
        for prefix in GATE["PUBLIC"]:
            (self.root / prefix / "Bindings.generated.swift").write_text(
                'let id = "new-family-4"\nstruct NewFamilyAdapter {}\nlet title = "Private Variant"\n'
                '// NewFamily in an explanation\nlet label = "WORKSPACE-TRACE"\n')
        self.assertEqual([(path, line) for path, line, _ in GATE["scan"](self.root)],
                         [(prefix + "/Bindings.generated.swift", i) for prefix in GATE["PUBLIC"] for i in (1, 2, 3)])

    def test_shared_engine_source_includes_cli_but_not_engine_modules(self):
        shared = self.root / "Backends/MLX/Sources"
        cli = shared / "DInferenceCLI/CLIOptions.swift"
        cli.parent.mkdir(parents=True, exist_ok=True)
        cli.write_text("struct NewFamilyAdapter {}")
        target = self.root / "Engines/example/Sources"
        target.mkdir(parents=True)
        (target / "Engine.swift").write_text("struct NewFamilyEngine {}")
        (shared / "Implementation").symlink_to(target)
        self.assertEqual([(p, n) for p, n, _ in GATE["scan"](self.root)],
                         [("Backends/MLX/Sources/DInferenceCLI/CLIOptions.swift", 1)])
        for alias in ("Hidden", "Hidden.swift"):
            with self.subTest(alias=alias):
                link = shared / alias
                link.symlink_to(self.root / "D")
                with self.assertRaises(ValueError):
                    list(GATE["scan"](self.root))
                link.unlink()

    def test_family_boundaries_and_non_literal_identities(self):
        self.model.write_text(json.dumps({"id": "new-family-4", "display": {"family": "ACE"}}))
        source = self.root / "D/Route.swift"
        source.write_text('let x = "WORKSPACE-TRACE"\nlet y = "swift_f0/core.py"\n'
                          'struct ACEAdapter {}\nlet fixed = "' + ('a' * 40) + '"\n')
        self.assertEqual([i for _, i, _ in GATE["scan"](self.root)], [3])
        self.assertEqual([i for _, i, _ in GATE["scan"](self.root, indirect=True)], [2, 4])

    def test_existing_compounds_and_quoted_urls(self):
        source = self.root / "D/Route.swift"
        source.write_text('let x = referenceKlein4B\nclass MLXMRT2Backend {}\nlet name = "swift-f0"\n'
                          'let x = "https://example.invalid/new-family-4"\n')
        self.assertEqual([n for _, n, _ in GATE["scan"](self.root)], [1, 2, 3, 4])

    def test_no_trade_between_files_or_new_debt_after_zero(self):
        check = GATE["regressions"]
        self.assertTrue(list(check({"added": 1}, {"removed": 10})))
        self.assertTrue(list(check({"added": 1}, {})))
        self.assertFalse(list(check({}, {"removed": 1})))

    def test_missing_or_misidentified_source_is_not_a_pass(self):
        self.model.write_text('{"id":"wrong"}')
        with self.assertRaises(ValueError):
            list(GATE["scan"](self.root))
        self.model.unlink()
        with self.assertRaises(ValueError):
            list(GATE["scan"](self.root))
