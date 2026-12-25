#!/bin/bash
# D-RC-01 D15. Lead only, idle console and existing local dependencies.
set -euo pipefail
umask 077
unset CDPATH
if [[ $# != 2 || $1 != --run-isolated || ( $2 != en && $2 != zh-Hans ) ]]; then
    echo 'Usage: E=<external run directory> bash scripts/acceptance/rc01/audit.sh --run-isolated en|zh-Hans' >&2
    exit 2
fi
cd "$(dirname "$0")/../../.."
exec /usr/bin/python3 -I -B - "$2" <<'PY'
import fcntl
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys
import uuid

def require(ok, reason):
    if not ok:
        raise SystemExit("D15 refused: " + reason)

def read(path):
    return plistlib.loads(path.read_bytes())

def write(path, value):
    with path.open("xb") as stream:
        plistlib.dump(value, stream)

uid = os.getuid()
volume = Path("/Volumes/CodexProjects")
development = volume / "Codex/D-Development"
trials = development / "AgentTrials/D-REL-01"
base = Path(os.environ.get("E", ""))
resources = Path(os.environ.get("D_DEVELOPMENT_RESOURCES", trials / "run-20261225-close04/resources"))
packages = development / "SourcePackages-App"
source = Path("DUITests/RC01AccessibilityTests.swift")
require(volume.is_mount() and source.is_file() and Path.cwd().stat().st_dev == volume.stat().st_dev,
        "external source volume")
require(base.parent == trials and re.fullmatch(r"run-[A-Za-z0-9.-]+", base.name), "set E to an external trial")
evidence = base / "evidence"
for path in (evidence, resources, packages):
    require(path.is_dir() and path.resolve() == path and development in path.parents
            and path.stat().st_dev == volume.stat().st_dev and path.stat().st_uid == uid,
            "expected an existing owned external directory: " + str(path))
require((packages / "checkouts").is_dir() and resources.name == "resources" and (resources / "Engines").is_dir(),
        "missing prepared inputs")
require(shutil.disk_usage(volume).free >= 60_000_000_000, "less than 60 GB free")

def console():
    require(uid == os.geteuid() == os.stat("/dev/console").st_uid and uid > 0, "console UID")

console()
lock = os.open(evidence / ".rc01-audit.lock", os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
session = str(uuid.uuid4()).upper()
run = evidence / ("D15-" + session)
run.mkdir(mode=0o700)
print("D15 evidence", run, flush=True)
temp = run / ".rc01-tmp"
temp.mkdir()
env = {k: os.environ[k] for k in ("HOME", "LOGNAME", "USER", "DEVELOPER_DIR", "LANG") if k in os.environ}
env.update(PATH="/usr/bin:/bin:/usr/sbin:/sbin", TMPDIR=str(temp), GIT_TERMINAL_PROMPT="0",
           GIT_OPTIONAL_LOCKS="0", GIT_ALLOW_PROTOCOL="file", PYTHONDONTWRITEBYTECODE="1")
language = sys.argv[1]
prefix = f"org.d-workbench.rc01.audit.u{uid}.s{session.lower()}"
dd = run / "DerivedData"
products = dd / "Build/Products"
debug = products / "Debug"
app = debug / "RC01AuditHost.app"
runner = debug / "DUITests-Runner.app"
tests = runner / "Contents/PlugIns/DUITests.xctest"
case = "RC01AccessibilityTests/testWorkbenchAccessibility"
revision = subprocess.check_output(["/usr/bin/git", "--no-optional-locks", "rev-parse", "HEAD"],
                                   env=env, text=True, timeout=10).strip()
(run / "run.json").write_text(json.dumps(dict(revision=revision, session=session, uid=uid, language=language,
                                             bundle=prefix + ".D", app=str(app), test=case), indent=2) + "\n")
common = ["-destination", "platform=macOS,arch=arm64", "-parallel-testing-enabled", "NO",
          "-only-testing:DUITests/" + case]

def execute(name, command, seconds):
    with (run / (name + ".log")).open("xb") as log:
        log.write((json.dumps(command) + "\n").encode())
        log.flush()
        try:
            status = subprocess.run(command, env=env, stdout=log, stderr=subprocess.STDOUT,
                                    timeout=seconds, stdin=subprocess.DEVNULL).returncode
        except subprocess.TimeoutExpired:
            log.write(b"\nTIMEOUT: inspect any remaining instance before another run\n")
            status = 124
    print(name, status, flush=True)
    return status

# Only the test host gets these inputs. Keep the project's Debug signing settings.
info = read(Path("D/Info.plist"))
for key in ("CFBundleDocumentTypes", "CFBundleURLTypes", "UTImportedTypeDeclarations"):
    info.pop(key, None)
info["UTExportedTypeDeclarations"] = [item for item in info["UTExportedTypeDeclarations"]
                                      if item["UTTypeIdentifier"] == "org.d-workbench.canvas-item"]
strings = json.loads(Path(f"Packages/UI/Sources/UI/Resources/Localization/{language}.json").read_text())["strings"]
keys = set(re.findall(r'"([A-Za-z][A-Za-z0-9.-]+)"', source.read_text()))
keys.update("start.picker." + kind for kind in ("text", "image", "audio", "video"))
info.update(DRC01Session=session, DRC01Language=language, DRC01Labels={k: strings[k] for k in keys if k in strings})
write(run / "Host.plist", info)
entitlements = read(Path("D/D.entitlements"))
entitlements.pop("com.apple.security.network.client", None)
write(run / "Host.entitlements", entitlements)
build = execute("build", [
    "/usr/bin/xcodebuild", "-workspace", "D.xcworkspace", "-scheme", "D", "-configuration", "Debug",
    "-derivedDataPath", str(dd), "-clonedSourcePackagesDirPath", str(packages),
    "-disableAutomaticPackageResolution", "-onlyUsePackageVersionsFromResolvedFile", "-skipPackageUpdates",
    *common, "D_DEVELOPMENT_RESOURCES=" + str(resources),
    "D_PRODUCT_FILE_NAME=RC01AuditHost", "D_DISPLAY_NAME=RC01AuditHost",
    "PRODUCT_BUNDLE_IDENTIFIER=" + prefix + ".$(TARGET_NAME:rfc1034identifier)",
    "RC01_INFO_D=" + str(run / "Host.plist"), "INFOPLIST_FILE=$(RC01_INFO_$(TARGET_NAME))",
    "RC01_ENT_D=" + str(run / "Host.entitlements"), "RC01_ENT_DUITests=DUITests/DUITests.entitlements",
    "CODE_SIGN_ENTITLEMENTS=$(RC01_ENT_$(TARGET_NAME))",
    "SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) DEBUG RC01_AUDIT D_STOREKIT_TEST_HOST",
    "build-for-testing"], 1800)
if build:
    sys.exit(build)

for path, suffix in ((app, ".D"), (runner, ".DUITests.xctrunner"), (tests, ".DUITests")):
    require(path.resolve() == path and path.stat().st_uid == uid, "unexpected product location")
    meta = read(path / "Contents/Info.plist")
    require(meta["CFBundleIdentifier"] == prefix + suffix, "unexpected identity " + suffix)
    require(execute("verify" + suffix, ["/usr/bin/codesign", "--verify", "--strict", str(path)], 45) == 0,
            "signature " + suffix)
host = read(app / "Contents/Info.plist")
require(host.get("DRC01Session") == session and host["CFBundleExecutable"] == "RC01AuditHost"
        and host.get("DRC01Labels") == info["DRC01Labels"]
        and not any(key in host for key in ("CFBundleDocumentTypes", "CFBundleURLTypes", "UTImportedTypeDeclarations"))
        and host["UTExportedTypeDeclarations"] == info["UTExportedTypeDeclarations"]
        and "DReviewLaunchMode" not in host, "host marker or associations")
signed = subprocess.check_output(["/usr/bin/codesign", "-d", "--entitlements", "-", "--xml", str(app)],
                                 env=env, timeout=30)
(run / "Signed.plist").write_bytes(signed)
grants = plistlib.loads(signed)
require(grants.get("com.apple.security.app-sandbox") is True and not grants.get("com.apple.security.network.client"),
        "expected offline sandbox")

# Keep the generated xctestrun intact. The filtered copy is alongside it for __TESTROOT__.
original, = products.glob("*.xctestrun")
spec = read(original)
if "TestConfigurations" in spec:
    config, = spec["TestConfigurations"]
    require(config.get("IsEnabled", True), "disabled test configuration")
    target, = [t for t in config["TestTargets"] if t["BlueprintName"] == "DUITests"]
    config["TestTargets"] = [target]
else:
    target = spec["DUITests"]
    spec = {k: v for k, v in spec.items() if k == "DUITests" or k.startswith("__")}

for key, expected in (("TestHostPath", runner), ("TestBundlePath", tests), ("UITargetAppPath", app)):
    path = target[key].replace("__TESTROOT__", str(products)).replace("__TESTHOST__", str(runner))
    require(Path(path).resolve() == expected, "unexpected " + key)
require(target["BlueprintName"] == "DUITests" and not target.get("SkipTestIdentifiers")
        and not target.get("UseDestinationArtifacts"), "unexpected test configuration")
target.update(OnlyTestIdentifiers=[case], ParallelizationEnabled=False, SystemAttachmentLifetime="keepNever",
              UserAttachmentLifetime="keepAlways", UITargetAppCommandLineArguments=[], UITargetAppEnvironmentVariables={})
variables = target.setdefault("EnvironmentVariables", {})
require(not any(k.startswith("D_") for k in variables), "unexpected launch overrides")
variables.update(D_RC01_AUDIT="1", D_RC01_UID=str(uid), D_RC01_SESSION=session,
                 D_RC01_DEBUG=str(debug), NSUnbufferedIO="YES")
spec_path = products / "D15.xctestrun"
write(spec_path, spec)
console()
result = run / "Audit.xcresult"
status = execute("audit", [
    "/usr/bin/xcodebuild", "test-without-building", "-xctestrun", str(spec_path), *common,
    "-resultBundlePath", str(result), "-collect-test-diagnostics", "never",
    "-test-timeouts-enabled", "YES", "-default-test-execution-time-allowance", "900",
    "-maximum-test-execution-time-allowance", "900"], 1020)

# Both transports carry the same sequence. Equal issues have distinct numbers.
records = {}
def record(data):
    try:
        row = json.loads(data)
    except (ValueError, UnicodeError):
        return
    if isinstance(row, dict) and row.get("session") == session:
        index = int(row["sequence"])
        require(records.setdefault(index, row) == row, "conflicting events")

attachments = run / "attachments"
if result.exists() and status != 124:
    execute("export", ["/usr/bin/xcrun", "xcresulttool", "export", "attachments", "--path", str(result),
                       "--output-path", str(attachments)], 90)
for path in sorted(attachments.glob("*")):
    if not path.is_file() or path.is_symlink() or path.name == "manifest.json":
        continue
    record(path.read_bytes())
with (run / "audit.log").open("rb") as stream:
    for line in stream:
        if b"RC01_AX {" in line:
            record(line.split(b"RC01_AX ", 1)[1])
events = [records[i] for i in sorted(records)]

def routes(state):
    return [row["route"] for row in events if row["state"] == state]

planned, audited = routes("planned"), routes("audited")
for name in sorted(set(planned) - set(audited + routes("failed") + routes("skipped"))):
    events.append(dict(session=session, route=name, state="skipped", reason=f"Missing terminal record, xcodebuild={status}"))
with (run / "audit.jsonl").open("x") as out:
    for row in events:
        out.write(json.dumps(row, ensure_ascii=False) + "\n")
summary = {state: len(routes(state)) for state in ("planned", "audited", "issue", "failed", "skipped", "excluded")}
summary.update(xcodebuild=status, bundle=prefix + ".D", session=session, language=language, uid=uid, revision=revision)
if not planned or not routes("closed"):
    summary["incomplete"] = "Missing plan or confirmed shutdown. Inspect audit.log and retained host before retry."
print(json.dumps(summary), flush=True)
(run / "summary.json").write_text(json.dumps(summary, indent=2) + "\n")
if status:
    sys.exit(status)
require(planned and planned == audited and planned == routes("started") and routes("closed") == ["host"]
        and sorted(records) == list(range(1, len(records) + 1))
        and routes("verified") == ["host"] and not routes("failed") and not routes("skipped"),
        "missing or incomplete evidence")
if routes("issue") or any(int(row["issues"]) for row in events if row["state"] == "audited"):
    sys.exit(1)
# Even a clean fixture run does not certify the unexercised production states.
sys.exit(3 if routes("excluded") else 0)
PY
