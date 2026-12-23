#!/usr/bin/env python3
"""Summarize the logs of one scripts/test-workbench.sh run. Exit 0 only when nothing
failed except the check the user accepted on 2026-12-23, which is always listed."""

import re
import sys

# D-CLOSE-02: a 2-3/255 color difference, known and accepted by the user. Neither the
# test nor its threshold changed. Any other issue in the same method still fails the run.
ACCEPTED = ("categoryFeedbackUsesTheUnengagedSlotInBothRenderingBranches()", "leaked.isEmpty")


def summarize(text):
    runs = re.findall(r"^[✔✘] Test run with (\d+) tests? in \d+ suites? (passed|failed)", text, re.M)
    issues = {}
    for name, detail in re.findall(r"^✘ Test (?!run with)(.+?) recorded an issue (.*)$", text, re.M):
        issues.setdefault(name.split(" with ")[0], []).append(detail)
    failed = {name.split(" with ")[0] for name in re.findall(
        r"^✘ Test (?!run with|case )(.+?) failed after ", text, re.M)} | set(issues)
    skipped = re.findall(r"^➜ Test (.+?) skipped(?:[.:] *(.*))?$", text, re.M)
    cases = {}
    for name, state in re.findall(r"^Test Case '-\[(.+?)\]' (passed|failed|skipped)", text, re.M):
        cases[name] = state
    accepted = {name for name in failed if name == ACCEPTED[0]
                and issues.get(name) and all(ACCEPTED[1] in detail for detail in issues[name])}
    bad = sorted(failed - accepted) + sorted(name for name, state in cases.items() if state == "failed")
    skips = [(name, reason.strip('"')) for name, reason in skipped] + [
        (name, "") for name, state in sorted(cases.items()) if state == "skipped"]
    total = sum(int(count) for count, _ in runs) + len(cases)
    # A crashed or interrupted runner prints no final line for its bundle.
    complete = total > 0 and len(runs) == len(re.findall(r"^◇ Test run started", text, re.M))
    if any(state == "failed" for _, state in runs) and not failed:
        bad.append("Swift Testing run failed without naming a test")
    return {"total": total, "accepted": sorted(accepted), "failed": bad, "skipped": skips,
            "passed": total - len(accepted) - len(bad) - len(skips), "complete": complete}


def main(paths):
    result = summarize("\n".join(open(path, encoding="utf-8", errors="replace").read() for path in paths))
    print("\n== 工作台测试汇总 ==")
    print("共 {total} 项：通过 {passed}".format(**result)
          + "，失败 {}，已知且用户接受 {}，跳过 {}".format(
              len(result["failed"]), len(result["accepted"]), len(result["skipped"])))
    for name in result["failed"]:
        print("  失败  " + name)
    for name in result["accepted"]:
        print("  已知，用户接受  " + name)
    for name, reason in result["skipped"]:
        print("  跳过  " + name + ("：" + reason if reason else ""))
    if not result["complete"]:
        print("  没有完整的结束记录，结果不可用。")
    return 0 if result["complete"] and not result["failed"] else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
