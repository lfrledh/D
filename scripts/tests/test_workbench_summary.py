import importlib.util
from pathlib import Path
import unittest

path = Path(__file__).resolve().parents[1] / "summarize-workbench-tests.py"
spec = importlib.util.spec_from_file_location("workbench_summary", path)
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
COLOR = module.ACCEPTED[0]


class WorkbenchSummaryTests(unittest.TestCase):
    def test_counts_and_skips(self):
        value = module.summarize('◇ Test run started.\n➜ Test a() skipped: "needs a disk"\n✔ Test b() passed after 1 seconds.\n'
                                 "✔ Test run with 2 tests in 1 suite passed after 1 seconds.\n"
                                 "Test Case '-[T.C testOne]' passed (0.1 seconds).\n")
        self.assertEqual((value["total"], value["passed"], value["skipped"]), (3, 2, [("a()", "needs a disk")]))
        self.assertTrue(value["complete"])

    def test_only_the_accepted_expectation_is_tolerated(self):
        run = "✘ Test run with 1 test in 1 suite failed after 1 seconds with 1 issue.\n"
        known = "✘ Test " + COLOR + " recorded an issue at A.swift:1:1: Expectation failed: leaked.isEmpty\n"
        other = "✘ Test " + COLOR + " recorded an issue at A.swift:2:1: Expectation failed: x == y\n"
        self.assertEqual(module.summarize(known + run)["failed"], [])
        self.assertEqual(module.summarize(known + run)["accepted"], [COLOR])
        self.assertEqual(module.summarize(known + other + run)["failed"], [COLOR])

    def test_parameterized_and_xctest_failures_are_named(self):
        value = module.summarize("✘ Test f(x:) recorded an issue with 1 argument x → 1 at A.swift:1:1: bad\n"
                                 "✘ Test f(x:) with 2 test cases failed after 1 seconds with 1 issue.\n"
                                 "✘ Test run with 1 test in 1 suite failed after 1 seconds with 1 issue.\n"
                                 "Test Case '-[T.C testTwo]' failed (0.1 seconds).\n")
        self.assertEqual(value["failed"], ["f(x:)", "T.C testTwo"])

    def test_missing_end_is_not_a_pass(self):
        self.assertFalse(module.summarize("◇ Test run started.\n✔ Test b() passed after 1 seconds.\n")["complete"])
