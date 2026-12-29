import importlib.util
import json
from pathlib import Path
import tempfile
import unittest

SPEC = importlib.util.spec_from_file_location("ui_consistency", Path(__file__).parents[1] / "check-ui-consistency.py")
GUARD = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(GUARD)


class UIConsistencyGuardTests(unittest.TestCase):
    def test_split_extension_prefix_belongs_to_its_receiver(self):
        owner = 'public struct Panel: View {\n    func word(_ key: String) -> String { text("library." + key) }\n}'
        target = 'extension Panel { func show() { word("name") } }'
        inputs = [("A/Panel.swift", owner), ("A/Panel+List.swift", target),
                  ("B/Panel+More.swift", target.replace("name", "other")),
                  ("A/Panel+Actions.swift", 'extension Other { func test() { word("wrong") } }')]
        keys = {"library.name", "library.other", "library.wrong"}
        refs, _ = GUARD.consumer_keys(inputs, [], keys)
        self.assertEqual(refs, {"library.name"})
        extension = ('public extension Panel: Identifiable { func show() { '
                     'self.word("name"); obj.word("other"); nested("wrong") } }\n'
                     'extension Other { func f() { word("other") } }\nfunc free() { word("wrong") }')
        nested = '    struct N { func nested(_ key: String) -> String { text("library." + key) } }\n'
        refs, _ = GUARD.consumer_keys([("Panel.swift", owner[:-1] + nested + "}"),
                                       ("Panel+Use.swift", extension)], [], keys)
        self.assertEqual(refs, {"library.name"})

    def test_name_allowlist_covers_both_languages_and_requires_a_reason(self):
        data = {"en": {"about": "About D", "other": "Open D project", "media": "3D"},
                "zh-Hans": {"cn": "由D保管", "bad": "D"}}
        rules = """| `about` | 关于 |
| `bad` |   |
| `old` | 曾有 |
"""
        self.assertCountEqual(GUARD.product_name_problems(data, rules),
                              ["未列名 cn", "未列名 other", "未列名 bad", "过期 old"])

    def test_archived_issue_id_has_copy_without_a_second_translation(self):
        code = '''// DIssue("示例")
DIssue(nodeID: id, port: port, code: "missing.key")
DIssue("内嵌正文", code: "good.key")
DIssue(code: "good.key", arguments: cause(DIssue("里面", code: "good.key")))
DIssue(raw, code: historicalCode)
DIssue(code: "good.key")'''
        self.assertEqual(list(GUARD.issue_language_problems(code, {"good.key"})),
                         [(2, "missing.key"), (3, "中文正文"), (4, "中文正文")])

    def test_issue_calls_include_interpolation_named_arguments_and_english(self):
        source = '''// DIssue("example")
let sample = "DIssue(ignored)"
throw DIssue("Input failed", nodeID: owner)
throw DIssue(
    "文件 \\(name) 不可用", port: "input")
throw DIssue("known", nodeID: owner, code: "stable.key")
throw DIssue(presenting: error, fallbackCode: "stable.key")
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

    def test_copy_guard_rejects_each_regression(self):
        zh = {"old.noun": "素材", "dots": "选取...", "spacing": "在Mac 上",
              "common.action.selectItem": "选择", "other.select": "选择",
              "help.unused": "提示", "baseline02.new": "字段"}
        en = {"old.noun": "Asset", "dots": "Pick…", "spacing": "On Mac",
              "common.action.selectItem": "Select item", "other.select": "Select item",
              "help.unused": "Hint", "baseline02.new": "Field"}
        found = GUARD.copy_findings(zh, en, set(zh)-{"help.unused"}, {"other.select"}, set())
        self.assertEqual({row[0] for row in found}, set(GUARD.COPY_LABELS))
        expected = {"common.action.selectItem", "other.select"}
        self.assertTrue(any(rule == "duplicate_command" and {key,detail} == expected
                            for rule,key,detail in found))

    def test_copy_guard_resolves_suffix_helpers_dynamic_families_and_real_buttons(self):
        swift = r'''func word(_ key: String) -> String { workflowText(language, "fields." + key) }
        let caption = word("title")
        Button(workflowText(language, "actions.save")) { save() }
        Button("actions.done") { done() }
        Text(workflowText(language, "models.\(model.id).status"))
        let name = workflowText(language, "state." + phase.rawValue)
        let metric = workflowText(language, "metrics." + sample.id + ".unit")
        baselineText(language, "label.value")
        ForEach(["first","second"], id: \.self) { key in Button(word(key)) {} }
        word(ready ? "enabled" : "disabled")
        '''
        keys={"fields.title", "fields.orphan", "models.a.status", "models.a.title", "state.loading",
              "metrics.length.unit", "metrics.length.label", "baseline02.ui.label.value",
              "fields.first","fields.second","fields.enabled","fields.disabled", "actions.save","actions.done","menu.a.name"}
        refs, commands = GUARD.consumer_keys([("Demo.swift", swift)], [("help.json", '{"name_key":"menu.a.name"}')], keys)
        self.assertEqual(refs, keys-{"fields.orphan","models.a.title","metrics.length.label"})
        self.assertEqual(commands, {"actions.save","actions.done"})

    def test_copy_guard_waiver_matches_exact_problem_and_key(self):
        zh = {"model.a":"素材","model.b":"素材","baseline02.allowed":"资产"}
        en = {"model.a":"Item","model.b":"Item","baseline02.allowed":"Asset"}
        results=GUARD.copy_findings(zh,en,set(zh),{},{"baseline02.allowed"})
        approved={("forbidden_term","model.a","素材")}
        self.assertEqual(set(results)-approved,{("forbidden_term","model.b","素材")})


if __name__ == "__main__":
    unittest.main()
