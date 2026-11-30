import importlib.util
import json
from pathlib import Path
import tempfile
import unittest

SPEC = importlib.util.spec_from_file_location("ui_consistency", Path(__file__).parents[1] / "check-ui-consistency.py")
GUARD = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(GUARD)


class UIConsistencyGuardTests(unittest.TestCase):
    def test_issue_calls_include_interpolation_named_arguments_and_english(self):
        source = '''// WorkflowIssue("example")
let sample = "WorkflowIssue(ignored)"
throw WorkflowIssue("Input failed", nodeID: owner)
throw WorkflowIssue(
    "文件 \\(name) 不可用", port: "input")
throw WorkflowIssue("known", nodeID: owner, code: "stable.key")
throw WorkflowIssue(presenting: error, fallbackCode: "stable.key")
'''
        self.assertEqual(list(GUARD.uncoded_literal_issues(source)), [3, 4])

    def test_duplicate_keys_and_invalid_reference_placeholders_are_rejected(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            original = GUARD.PACKS
            try:
                GUARD.PACKS = root
                (root / "en.json").write_text('{"locale":"en","strings":{"a":"one","a":"two"}}')
                GUARD.load_packs()
                self.assertIn("duplicate key: a", GUARD.PACK_LOAD_PROBLEMS[0])
                GUARD.PACK_LOAD_PROBLEMS.clear()
                errors = GUARD.pack_problems({"zh-Hans": {"a": "错误 {"}, "en": {"a": "Error"}})
                self.assertTrue(any("unclosed placeholder" in x for x in errors))
            finally:
                GUARD.PACKS = original
                GUARD.PACK_LOAD_PROBLEMS.clear()

    def test_file_only_japanese_pack_accepts_kanji_and_checks_keys_and_arguments(self):
        packs = {"zh-Hans": {"a": "文件 {name}"}, "en": {"a": "File {name}"}, "ja": {"a": "書類 {name}"}}
        self.assertEqual(GUARD.pack_problems(packs), [])
        packs["ja"]["a"] = "書類 {other}"
        self.assertTrue(any("占位符不一致" in x for x in GUARD.pack_problems(packs)))
        packs["ja"] = {}
        self.assertTrue(any("缺少 a" in x for x in GUARD.pack_problems(packs)))
        packs["en"]["a"] = "中文 {name}"
        self.assertTrue(any("en: 含中文" in x for x in GUARD.pack_problems(packs)))


if __name__ == "__main__":
    unittest.main()
