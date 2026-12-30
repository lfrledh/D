#!/usr/bin/env python3
"""Track source-level architecture regressions. SwiftPM enforces target direction."""
from collections import Counter, defaultdict
from itertools import combinations
from pathlib import Path
import argparse
import json
import re

ROOT = Path(__file__).resolve().parents[1]
BASELINE = ROOT / "scripts/architecture-baseline.json"
TYPE = re.compile(r'^(?:@\w+(?:\([^)]*\))?\s+)*(?:public |private |fileprivate |internal |package |final |open |nonisolated |indirect )*(class|struct|actor|enum|protocol|typealias)\s+([A-Z]\w+)')
MEMBER = re.compile(r'\b(public|open)\s+(?:(?:\w+|\w+\(set\))\s+)*(?:func|var|let)\s+(\w+)')
TOKEN = re.compile(r'\b[A-Za-z_]\w*')
LARGE = 1500


def folders(sources, layer):
    declarations, tokens = {}, defaultdict(set)
    for path, body in sources.items():
        rel = path.parts
        if rel[:4] != ("Packages", "UI", "Sources", layer) or 'generated' in path.name:
            continue
        group = "(root)" if len(rel) == 5 else rel[4]
        if layer == "UI" and group == "Views" and len(rel) > 6:
            group += "/" + rel[5]
        for line in body.splitlines():
            found = TYPE.match(line)
            if found and "private " not in line[:found.start(1)]:
                declarations.setdefault(found[2], group)
        tokens[group].update(re.findall(r'\b[A-Z]\w*\b', re.sub(r'//.*', '', body)))
    edges = {key: {declarations.get(t) for t in names} for key, names in tokens.items()}
    return [f"{a} <-> {b}" for a, b in combinations(sorted(edges), 2)
            if b in edges[a] and a in edges[b]]


def measure(root, details=False):
    def source_files(roots):
        for prefix in roots:
            folder = root / prefix
            if not folder.is_dir():
                raise SystemExit(f"Missing source tree: {folder}")
            for path in sorted(folder.rglob("*.swift")):
                yield path.relative_to(root), path.read_text(encoding="utf-8")

    # pathlib.rglob does not traverse the SwiftPM links into engine modules.
    # Count each implementation and its tests at their physical source paths.
    def engines(leaf):
        return sorted(p.relative_to(root) for p in (root / "Engines").glob("*/" + leaf) if p.is_dir())

    product = dict(source_files(("D", "Sources", "Packages/UI/Sources", "Backends/MLX/Sources",
                                 *engines("Sources"), *engines("Shared"), *engines("InspectionIndex"))))
    if not all(any(f.parts[:4] == ("Packages", "UI", "Sources", key) for f in product)
               for key in ("DWorkbench", "UI")):
        raise SystemExit("Missing workbench or UI modules")
    tests = dict(source_files(("DTests", "Tests", "Packages/UI/Tests", "Backends/MLX/Tests", *engines("Tests"))))
    # Conservative lower bound. A production reference with a homonymous member
    # prevents classification as test-only. Confirm actual ownership before removal.
    api, use, trial = defaultdict(list), Counter(), set()
    for path, text in product.items():
        text = re.sub(r'//.*', '', text)
        for m in MEMBER.finditer(text):
            api[m[2]].append(str(path))
        use.update(TOKEN.findall(MEMBER.sub('', text)))
    for text in tests.values():
        trial.update(TOKEN.findall(re.sub(r'//.*', '', text)))
    only = sorted(f"{p}:{name}" for name in trial.intersection(api).difference(use)
                  for p in api[name])
    pairs = {key: folders(product, key) for key in ("DWorkbench", "UI")}
    if details:
        print(json.dumps(dict(pairs=pairs, testOnly=only), ensure_ascii=False, indent=2))
    large = {str(p): len(v.splitlines()) for p, v in {**product, **tests}.items()
             if len(v.splitlines()) > LARGE}
    return {"pairs": {k: len(v) for k, v in pairs.items()}, "testOnly": len(only), "large": large}


def regressions(new, old):
    for section in ('large', 'pairs'):
        for name, size in new[section].items():
            ceiling = old[section].get(name, LARGE if section == "large" else 0)
            if size > ceiling:
                yield f"{name}: {ceiling} -> {size}"
    if new["testOnly"] > old["testOnly"]:
        yield f"testOnly: {old['testOnly']} -> {new['testOnly']}"


def main():
    cli = argparse.ArgumentParser()
    cli.add_argument("--details", action="store_true")
    cli.add_argument("--lower-baseline", action="store_true")
    args = cli.parse_args()
    before = json.loads(BASELINE.read_text())
    after = measure(ROOT, args.details)
    print(f"Architecture: pairs {after['pairs']}, test-only {after['testOnly']}, large files {len(after['large'])}")
    problems = list(regressions(after, before))
    if problems:
        raise SystemExit("\n".join(problems))
    if args.lower_baseline:
        BASELINE.write_text(json.dumps(after, indent=2, sort_keys=True) + "\n")


if __name__ == "__main__":
    main()
