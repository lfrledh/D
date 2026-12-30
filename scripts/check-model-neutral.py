#!/usr/bin/env python3
"""One count per matching source line. Only migration debt can decrease."""
import argparse
from collections import Counter
import json
from pathlib import Path
import re
import runpy

ROOT = Path(__file__).resolve().parents[1]
BASELINE = ROOT / "scripts/model-neutral-baseline.json"
PUBLIC = ("Sources", "Packages/UI/Sources", "D", "Backends/MLX/Sources")
# Family spellings also used in implementation identifiers, retired records
# and component names. Declarations automatically extend this vocabulary.
FAMILIES = set("""
klein flux flux2 fluxdev qwen qwen2 qwen25 qwen35 qwen38 ltx ltx23 ltx25
wan wan21 wan22 minimax h3 ace acestep mrt2 magenta swiftf0 gemma gemma3
stableaudio sa3 qixuan bigvgan
""".split())
IDENTIFIER = re.compile(r"[A-Za-z][A-Za-z0-9]*")
COMPONENT = re.compile(r"[A-Z]+(?![a-z])[0-9]*|[A-Z]?[a-z]+[0-9]*|[A-Z]+[0-9]*|[0-9]+")
SUFFIXES = {".swift", ".m", ".mm", ".c", ".cpp", ".h", ".metal", ".py"}


def vocabulary(root):
    """Match complete IDs, including punctuation, and identifier forms of families."""
    phrases = {"swift-f0", "swift f0", "stable-audio", "stable audio", "ace-step"}
    terms = set(FAMILIES)
    ids = set()
    for file in sorted((root / "Models").glob("*/model.json")):
        row = json.loads(file.read_text())
        key = row["id"]
        if not isinstance(key, str) or not key or key != file.parent.name or key in ids:
            raise ValueError(f"invalid declaration identity: {file}")
        ids.add(key)
        for desc in (row["display"].get("family"), row["display"].get("name")):
            if desc:
                if not desc.isascii() or not desc.isalnum():
                    phrases.add(desc.casefold())
                terms.add(re.sub('[^a-z0-9]', '', desc.casefold()))
    # The old catalog is a migration input until its removal. Never use the
    # absence of a declaration as evidence that a shipping model has gone.
    catalog = root / "Packages/UI/Sources/DWorkbench/Models/Resources/release-model-catalog.json"
    if catalog.exists():
        ids.update(e["id"] for e in json.loads(catalog.read_text())["entries"])
    if not ids:
        raise ValueError("model declaration index is empty")
    phrases.update(i.casefold() for i in ids)
    terms.update(re.sub("[^a-z0-9]", "", i.casefold()) for i in ids)
    terms.discard("")
    return terms, re.compile("|".join(map(re.escape, sorted(phrases, key=len, reverse=True))), re.I)


def symbols(code, words, literal):
    found = {match.group(0).casefold() for match in literal.finditer(code)}
    for identifier in IDENTIFIER.findall(code):
        tokens = [identifier.casefold()]
        parts = COMPONENT.findall(identifier)
        tokens.extend(p.casefold() for p in parts)
        tokens.extend(p.casefold().rstrip("0123456789") for p in parts)
        for part in parts:
            if part.isupper() and part[-1].isdigit():
                tokens.extend(part[i:].casefold() for i in range(1, len(part)) if len(part)-i >= 3)
        for i in range(len(parts)-1):
            tokens.append((parts[i]+parts[i+1]).casefold())
        found.update(words.intersection(tokens))
    return found


def separated(line, words):
    # Family names can span separators inside a path or a quoted value.
    for match in re.finditer(r"[A-Za-z0-9]+(?:[-_ ]+[A-Za-z0-9]+)+", line):
        components = re.split(r"[-_ ]+", match.group().casefold())
        for i in range(len(components)):
            joined = components[i]
            for item in components[i+1:]:
                joined += item
                if len(joined) > 128:
                    break
                if joined in words:
                    yield joined


def additional_hits(code, words):
    yield from separated(code, words)
    yield from re.findall(r"sm-music|sm-sfx|new9BLimits|[0-9a-fA-F]{40,64}", code)


def scan(root, *, indirect=False):
    words, literal = vocabulary(root)
    for tree in PUBLIC:
        folder = root / tree
        if not folder.is_dir():
            raise ValueError(f"Missing source tree: {tree}")
        for file in sorted(folder.rglob("*")):
            if file.is_symlink():
                # rglob silently skips linked source trees. Only private engine
                # modules may be linked from the shared build during migration.
                target = file.resolve(strict=True)
                engines = root.resolve() / "Engines"
                if (tree == "Backends/MLX/Sources" and target.is_dir()
                        and target.parent.parent == engines and target.name == "Sources"):
                    continue
                raise ValueError(f"Unexpected link in public sources: {file}")
            if file.suffix not in SUFFIXES or not file.is_file():
                continue
            path = file.relative_to(root).as_posix()
            if "LegacyMigration" in file.relative_to(folder).parent.parts:
                continue
            for n, line in enumerate(file.read_text(encoding="utf-8").splitlines(), 1):
                code = re.split(r'(?<!:)//', line, 1)[0].strip()
                if not code:
                    continue
                hits = set(additional_hits(code, words)) if indirect else symbols(code, words, literal)
                if hits:
                    yield path, n, sorted(hits)


def regressions(actual, before):
    for key, count in sorted(actual.items()):
        if count > before.get(key, 0):
            yield f"{key}: {before.get(key, 0)} -> {count}"


def reviewed_scans(root):
    """Only two exact outputs of the reviewed compiler may own model names."""
    raw = (list(scan(root)), list(scan(root, indirect=True)))
    generator = runpy.run_path(str(Path(__file__).with_name("generate-text-nodes.py")))
    outputs = generator["generate"](root, require_review=True)
    indexes = generator["INDEX"], generator["BACKEND"]
    for rel in (*indexes, generator["CATALOG"]):
        file = root / rel
        if (not file.is_file() or file.resolve(strict=True) != root.resolve() / rel
                or file.read_bytes() != outputs[rel].encode("utf-8")):
            raise ValueError(f"Stale or linked generated file: {rel}")
    return tuple([row for row in rows if Path(row[0]) not in indexes] for rows in raw)


def main():
    cli = argparse.ArgumentParser()
    cli.add_argument("--details", action="store_true")
    cli.add_argument("--lower-baseline", action="store_true")
    args = cli.parse_args()
    before = json.loads(BASELINE.read_text())
    hits, secondary = reviewed_scans(ROOT)
    supplemental = Counter("identity:" + p for p, _, _ in secondary)
    counts = Counter(p for p, _, _ in hits)
    print(f"Union: {len({(p, n) for p, n, _ in hits + secondary})} source lines")
    if args.details:
        for path, number, matches in hits + secondary:
            print(f"{path}:{number}: {', '.join(matches)}")
    print(f"Model references: {len(hits)} lines in {len(counts)} files")
    print(f"Separated names and pinned identities: {len(secondary)} in {len(supplemental)} files")
    errors = list(regressions(counts, before))
    errors.extend(regressions(supplemental, before))
    if errors:
        raise SystemExit("\n".join(errors))
    if args.lower_baseline:
        counts.update(supplemental)
        BASELINE.write_text(json.dumps(dict(counts), sort_keys=True, indent=2) + "\n")


if __name__ == "__main__":
    main()
