"""D-RC-01. Build an AppKit component host against an existing offline UI build."""
import csv
import hashlib
import json
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[3]
VIEWS = REPO / "Packages/UI/Sources/UI/Views"
MISSING = {15, 16, 19, 21, 26, 31, 33, 36, 38, 39, 48, 50, 52, 54, 55, 61, 62,
           65, 67, 69, 71, 72, 73, 74, 76, 80, 81, 82, 83, 84, 85, 87, 88, 91}
EXPECTED = {f"c4-{n}": str(n) for n in MISSING | {68, 89}}
EXPECTED["rc01-privacy"] = ""


def require(condition, reason):
    if not condition:
        raise SystemExit(reason)


def external(value):
    path = Path(value)
    volume = Path(*path.parts[:3])
    require(path.is_absolute() and path.resolve(strict=True) == path and path.is_dir()
            and len(path.parts) >= 4 and path.parts[1] == "Volumes"
            and volume.is_mount() and path.stat().st_dev == volume.stat().st_dev,
            f"Expected existing physical directory on mounted external volume: {path}")
    info = plistlib.loads(subprocess.check_output(["/usr/sbin/diskutil", "info", "-plist", str(volume)]))
    require(info.get("Internal") is False and info.get("MountPoint") == str(volume),
            "external disk required")
    return path


def environment(home):
    (home / "Library/Application Support").mkdir(parents=True, exist_ok=False)
    tmp = home / "tmp"
    tmp.mkdir()
    return dict(HOME=str(home), CFFIXED_USER_HOME=str(home), TMPDIR=str(tmp) + "/",
                PATH="/usr/bin:/bin:/usr/sbin:/sbin", LANG="en_US.UTF-8")


def presentation_sources(build):
    # As in C4 PrivateEdit.swift, compile the actual private declarations in the
    # caller's file. No checked-in replica. Abort on missing or ambiguous anchors.
    evidence = []
    def insert(match):
        name, marker = match.groups()
        path = VIEWS / (name + ".swift")
        lines = path.read_text().splitlines(keepends=True)
        starts = [i for i, line in enumerate(lines) if line.lstrip().startswith(marker)]
        require(len(starts) == 1, f"{name}: ambiguous or missing {marker}")
        start, = starts
        indent = re.match(r" *", lines[start])[0]
        end = next(i for i in range(start + 1, len(lines)) if lines[i].rstrip() == indent + "}")
        if start and lines[start - 1].strip() in ("@MainActor", "@MainActor @Observable"):
            start -= 1
        body = "".join(lines[start:end+1])
        changes = []
        # The format owner constructs the popover internally. Only seed its
        # presentation flag. Install the URL veto *inside* the child host.
        if "struct ChatFormatPopover<" in marker:
            flag = "@State private var isPresented = false"
            require(body.count(flag) == 1, "format flag changed")
            body = body.replace(flag, "@State private var isPresented = true")
            changes.append("initial presentation")
        if marker == "struct ModelAcquisitionInformation:":
            link = 'Link(source.url.host ?? t("source"), destination: source.url)'
            require(body.count(link) == 1 and body.count("Link(") == 1, "review new source links")
            body = body.replace(link, link + r'.environment(\.openURL, OpenURLAction { _ in .discarded })')
            changes.append("discard openURL at Link")
        evidence.append(dict(source=str(path.relative_to(REPO)), first=start+1, last=end+1,
                             sha256=hashlib.sha256("".join(lines[start:end+1]).encode()).hexdigest(),
                             adjustments=changes))
        return body

    template = (HERE / "Mount.swift").read_text()
    source = re.sub(r"^ *// @source (\S+) (.+)$", insert, template, flags=re.M)
    require("@source" not in source, "unresolved production component")
    (build / "sources.json").write_text(json.dumps(evidence, indent=2))
    (build / "Mount.swift").write_text(source)


def link(scratch, build):
    debug = (scratch / "debug").resolve(strict=True)
    require(scratch in debug.parents, "unexpected debug link")
    desc = json.loads((debug / "description.json").read_text())
    commands = {v["moduleName"]: v for v in desc["swiftCommands"].values()}
    for name in ("UI", "DDesign", "DWorkbench", "DInference"):
        require((debug / "Modules" / (name + ".swiftmodule")).exists(), "missing module " + name)
        if name == "DInference":
            continue
        info = commands[name]
        root = VIEWS.parent.parent / name
        require("-enable-testing" in info["otherArguments"] and
                {p.resolve() for p in root.rglob("*.swift")} ==
                {Path(p).resolve() for p in info["sources"] if root in Path(p).resolve().parents},
                f"need matching swift build --target UI in this checkout ({name})")
    # Follow only UI's dependency graph, never a test target or inference backend.
    # The transitive graph also lists the compiler plug-in's host-side
    # SwiftSyntax modules. Their -tool.o files are not runtime objects.
    tools = set(desc["targetDependencyMap"].get("EquatableMacros", []))
    todo, seen, objects = ["UI"], set(), set()
    while todo:
        name = todo.pop()
        if name in seen or name in tools or name.endswith(("Macros", "Plugin")):
            continue
        require("MLX" not in name and not name.endswith("Tests"), "unexpected target " + name)
        seen.add(name)
        todo.extend(desc["targetDependencyMap"].get(name, []))
        if name in commands:
            objects.update(map(Path, commands[name]["objects"]))
        else:
            objects.update((debug / (name + ".build")).rglob("*.o"))
    require({"UI", "DDesign", "DWorkbench", "DInference", "SwiftStreamingMarkdown", "MCP"} <= seen
            and objects and all(p.is_file() and debug in p.resolve().parents for p in objects),
            "incomplete or mismatched SwiftPM objects")
    inputs = build / "objects.txt"
    inputs.write_text("".join(str(p) + "\n" for p in sorted(objects)))
    for bundle in debug.glob("*.bundle"):
        if bundle.name.startswith(("UI_", "SwiftStreamingMarkdown_", "HighlightSwift_", "iosMath_")):
            require(bundle.resolve() == bundle, "unexpected resource alias")
            (build / bundle.name).symlink_to(bundle, target_is_directory=True)
    (build / "Engines").mkdir()
    flags = ["-I", str(debug / "Modules"), "-I", str(debug), "-F", str(debug)]
    other = commands["UI"]["otherArguments"]
    for i, arg in enumerate(other[:-1]):
        if arg in ("-Xcc", "-I", "-F", "-sdk", "-target"):
            flags += [arg, other[i+1]]
    for subpath in ("iosMath/iosMath", "swift-markdown/Sources/CAtomic/include",
                    "swift-cmark/src/include", "swift-cmark/extensions/include"):
        headers = scratch / "checkouts" / subpath
        if headers.is_dir():
            flags += ["-I", str(headers)]
    tool = build / "PanelShots"
    cmd = ["/usr/bin/xcrun", "swiftc", "-swift-version", "6", "-parse-as-library",
           "-module-name", "RC01Panels", "-DDEBUG", "-module-cache-path", str(build / "modules"),
           str(HERE / "Fixture.swift"), str(build / "Mount.swift"), str(HERE / "Capture.swift"),
           *flags, "-Xlinker", "-filelist", "-Xlinker", str(inputs),
           "-lz", "-lc++", "-Xlinker", "-ObjC", "-Xlinker", "-dead_strip", "-o", str(tool)]
    with (build / "link.log").open("xb") as log:
        subprocess.run(cmd, cwd=build, env=environment(build / "home"), check=True,
                       stdout=log, stderr=subprocess.STDOUT)
    return tool


def capture(tool, root, revision):
    errors, digests = [], {}
    with (root / "manifest.tsv").open("x", newline="") as output:
        fields = None
        for lang in ("zh-Hans", "en"):
            for theme in ("light", "dark"):
                variant = lang + "-" + theme
                folder = root / variant
                cmd = [str(tool), str(folder), revision, lang, theme, "-AppleLanguages",
                       "(" + lang + ")", "-AppleLocale", "zh_CN" if lang == "zh-Hans" else "en_US"]
                with (root / (variant + ".log")).open("xb") as log:
                    try:
                        subprocess.run(cmd, env=environment(root / ("home-" + variant)),
                                       cwd=tool.parent, check=True, timeout=300,
                                       stdout=log, stderr=subprocess.STDOUT)
                    except (subprocess.CalledProcessError, subprocess.TimeoutExpired) as error:
                        errors.append(f"{variant}: {type(error).__name__}")
                manifest = folder / "manifest.tsv"
                if not manifest.is_file():
                    errors.append(variant + " missing manifest")
                    continue
                seen = set()
                with manifest.open(newline="") as stream:
                    reader = csv.DictReader(stream, delimiter="\t", quoting=csv.QUOTE_NONE)
                    if fields is None:
                        fields = reader.fieldnames
                        writer = csv.DictWriter(output, fieldnames=fields, delimiter="\t", lineterminator="\n")
                        writer.writeheader()
                    for row in reader:
                        page = row["page"]
                        if (page in seen or EXPECTED.get(page) != row["c4"] or row["language"] != lang
                                or row["theme"] != theme or row["version"] != revision):
                            errors.append(f"{variant} bad identity {page}")
                        seen.add(page)
                        path = folder / row["file"]
                        if (row["status"] != "ok" or row["file"] != page + ".png"
                                or path.parent != folder or not path.is_file()
                                or path.is_symlink() or path.stat().st_size > 8 << 20
                                or hashlib.sha256(path.read_bytes()).hexdigest() != row["sha256"]):
                            errors.append(f"{variant} failed {page}")
                        else:
                            row["file"] = str(path.relative_to(root))
                            digests.setdefault(row["sha256"], []).append(row["file"])
                        writer.writerow(row)
                    if seen != EXPECTED.keys():
                        errors.append(f"{variant} matrix mismatch: {sorted(seen ^ EXPECTED.keys())}")
                output.flush()
    (root / "review.json").write_text(json.dumps(dict(
        errors=errors, identical=[paths for paths in digests.values() if len(paths) > 1]), indent=2))
    require(not errors, "\n".join(errors))
    print("AppKit component captures only. Review images and duplicates:", root / "manifest.tsv")


def main():
    scratch, parent = map(external, sys.argv[1:])
    require(REPO not in (parent, *parent.parents) and scratch not in (parent, *parent.parents)
            and not any(p.suffix.lower() in {".dproject", ".app"} for p in (parent, *parent.parents)),
            "use a dedicated evidence directory outside projects and scratch")
    require(shutil.disk_usage(parent).free > 60_000_000_000, "external volume below reserve")
    revision = subprocess.check_output(["/usr/bin/git", "--no-optional-locks", "rev-parse", "HEAD"],
                                       cwd=REPO, text=True).strip()
    root = Path(tempfile.mkdtemp(prefix="rc01-panels-", dir=parent))
    print("Evidence (including failures):", root, flush=True)
    build = root / "build"
    build.mkdir()
    presentation_sources(build)
    capture(link(scratch, build), root, revision)


if __name__ == "__main__":
    main()
