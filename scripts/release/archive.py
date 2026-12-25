#!/usr/bin/env python3
"""Assemble and check an App Store Connect archive. Local export only."""
from __future__ import annotations

import argparse
import datetime as dt
import hashlib
import json
from pathlib import Path
import os
import plistlib
import re
import shutil
import subprocess as sp
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
IDENTITY = ROOT / "Release/Identity.xcconfig"
NEEDS_DISTRIBUTION = 78


def identity(path):
    values = {}
    for line in path.read_text().splitlines():
        if not line.strip() or line.lstrip().startswith("//"):
            continue
        key, separator, value = line.partition("=")
        key = key.strip()
        if not separator or key in values or not re.fullmatch(r"D_[A-Z_]+", key):
            raise ValueError("发行配置需要唯一的 D_ 变量，每行一项")
        # Xcode treats a literal double slash as a comment even in a URL.
        values[key] = re.split(r"\s+//", value, maxsplit=1)[0].strip().strip('"').replace("$()", "")
    return values


def configuration(template, settings, output, revision, rehearsal):
    cfg = {k: template[k] for k in ("preparedResources", "signingConfig", "sourcePackages",
           "packageCache", "buildCacheRoot", "buildBudgetReference") if k in template}
    product = settings["D_PRODUCT_FILE_NAME"]
    if not product.strip() or "/" in product or product in {".", ".."}:
        raise ValueError("无效的产品文件名")
    bundle, team = settings["D_RELEASE_BUNDLE_ID"], settings["D_RELEASE_TEAM"]
    if rehearsal:
        if bundle or team:
            raise ValueError("演练限于正式标识和团队均留空的配置")
        bundle, team = "first-test.D.preview.rc01store" + revision[:12], template["signingTeam"]
    elif not bundle or bundle.startswith("first-test.D") or not team:
        raise ValueError("请配置正式 Bundle ID 和团队；未定时用 --rehearsal")
    if not re.fullmatch(r"[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+", bundle) or not re.fullmatch(r"[A-Z0-9]{10}", team):
        raise ValueError("无效的标识或团队")
    cfg.update(channel="store", configuration="Release", bundleID=bundle, signingTeam=team,
               sourceRoot=str(ROOT), productionCommit=revision, deliveryCommit=revision,
               outputApp=str(output / (product + ".app")), archivePath=str(output / (product + ".xcarchive")))
    return cfg


def certificate_names(listing, team):
    names = {}
    for line in listing.splitlines():
        match = re.search(r'([a-fA-F0-9]{40}) "([^"]+)"', line)
        if not match or not match[2].endswith(f"({team})") or "CSSMERR" in line:
            continue
        kind = match[2].split(":")[0]
        if kind in {"Apple Distribution", "Mac App Distribution", "3rd Party Mac Developer Application"}:
            names[match[1].upper()] = "app"
        elif kind in {"Mac Installer Distribution", "3rd Party Mac Developer Installer"}:
            names[match[1].upper()] = "installer"
    return names


def valid_profile(profile, cfg, now):
    ent = profile.get("Entitlements", {})
    team = cfg["signingTeam"]
    appid = ent.get("com.apple.application-identifier", ent.get("application-identifier"))
    expiry = profile.get("ExpirationDate")
    return (bool(profile.get("UUID")) and team in profile.get("TeamIdentifier", [])
            and "OSX" in profile.get("Platform", [])
            and isinstance(expiry, dt.datetime) and expiry > now
            and "ProvisionedDevices" not in profile and not profile.get("ProvisionsAllDevices")
            and not ent.get("com.apple.security.get-task-allow") and not ent.get("get-task-allow")
            and any(appid == f"{prefix}.{cfg['bundleID']}" for prefix in profile.get("ApplicationIdentifierPrefix", [])))


def export_settings(cfg, profile, certificates, now):
    missing = []
    app = {k for k, v in certificates.items() if v == "app"}
    installer = sorted(k for k, v in certificates.items() if v == "installer")
    if not app:
        missing.append("钥匙串缺少该团队的 Apple Distribution 证书和私钥")
    if not installer:
        missing.append("钥匙串缺少该团队的 Mac Installer Distribution 证书和私钥")
    if not valid_profile(profile, cfg, now):
        missing.append("缺少匹配团队、标识和有效期的 Mac App Store Connect 分发描述文件（装好后用 --profile 指定）")
    else:
        matches = app.intersection(hashlib.sha1(der).hexdigest().upper()
                                   for der in profile.get("DeveloperCertificates", []))
        if app and not matches:
            missing.append("描述文件不含本机可用的分发证书")
    if missing:
        return None, missing
    return dict(method="app-store-connect", destination="export", signingStyle="manual",
                signingCertificate=sorted(matches)[0], installerSigningCertificate=installer[0],
                teamID=cfg["signingTeam"], manageAppVersionAndBuildNumber=False,
                provisioningProfiles={cfg["bundleID"]: profile["UUID"]}), []


def reserve(output, cfg, template):
    if (not output.is_absolute() or output.resolve() != output or not output.parent.is_dir()
            or os.path.lexists(output)):
        raise ValueError("请指定全新、绝对、无链接的外盘输出目录，父目录需已存在")
    if (len(ROOT.parts) < 3 or ROOT.parts[1] != "Volumes" or
            not Path("/", "Volumes", ROOT.parts[2]).is_mount() or
            output.parent.stat().st_dev != ROOT.stat().st_dev):
        raise ValueError("输出必须在已挂载的项目外盘上")
    for source in (ROOT, template, *(Path(cfg[k]) for k in ("preparedResources", "signingConfig",
                  "sourcePackages", "packageCache", "buildCacheRoot", "buildBudgetReference") if k in cfg)):
        if output.is_relative_to(source.resolve()):
            raise ValueError("输出目录不能与工程、缓存或输入重叠")
    if shutil.disk_usage(output.parent).free < 60 * 10**9:
        raise ValueError("打包前至少需要 60 GB 空闲空间")
    output.mkdir(mode=0o700)


def validated_audit(folder, code, name):
    if code not in (0, 1):
        raise ValueError(f"自动检查脚本执行失败，退出码 {code}")
    if not (folder / "checks.md").stat().st_size:
        raise ValueError("检查表为空")
    inventory = (folder / "inventory.json").read_bytes()
    report = json.loads((folder / "checks.json").read_text())
    rows = report.get("checks", [])
    if (report.get("schemaVersion") != 1 or report.get("application") != name
            or not inventory or report.get("inventorySHA256") != hashlib.sha256(inventory).hexdigest()
            or report.get("exitCode") != code or report.get("passed") is not (code == 0)
            or [r.get("id") for r in rows] != list(range(1, 11))
            or any(r.get("status") not in ("通过", "不通过") for r in rows)
            or all(r["status"] == "通过" for r in rows) != (code == 0)):
        raise ValueError("检查表与本次执行不符")
    return report


def run(args):
    sha = sp.check_output(["git", "rev-parse", "--verify", "HEAD"], cwd=ROOT, text=True).strip()
    out = args.output
    settings = identity(IDENTITY)
    cfg = configuration(json.loads(args.config.read_text()), settings, out, sha, args.rehearsal)
    resume = args.evidence is not None
    audit_root = out / "audit"
    delivery = out
    if resume:
        # Never overwrite the first inspection or export a different build.
        if (not out.is_absolute() or out.resolve() != out or out.stat().st_dev != ROOT.stat().st_dev
                or Path(cfg["archivePath"]).resolve() != Path(cfg["archivePath"])
                or args.evidence.is_symlink() or not args.evidence.is_file()
                or json.loads((out / "build-config.json").read_text()) != cfg):
            raise ValueError("补证须使用同一配置、提交、归档及独立的证据文件")
        delivery = Path(tempfile.mkdtemp(prefix="verified-", dir=out))
        print(f"本次复检 {delivery}")
        audit_root = delivery / "audit"
        audit_root.mkdir(mode=0o700)
        shutil.copyfile(args.evidence, audit_root / "evidence.json")
    else:
        reserve(out, cfg, args.config)
    config = out / "build-config.json"
    archive = cfg["archivePath"]
    if not resume:
        config.write_text(json.dumps(cfg, indent=2) + "\n")
        sp.run([sys.executable, "-B", ROOT / "scripts/build-development-app.py", "--prepared-resources",
                "--config", config, "--run-root", out / "build"], cwd=ROOT, check=True)
    audit = [sys.executable, "-B", ROOT / "scripts/release/check_store.py",
             "--archive", archive, "--output", audit_root, "--config", IDENTITY]
    if resume:
        audit += ["--before", out / "audit/inventory.json"]
    status = sp.run(audit, cwd=ROOT).returncode
    validated_audit(audit_root, status, Path(cfg["outputApp"]).name)
    profile = {}
    if args.profile and args.profile.is_file():
        raw = sp.check_output(["/usr/bin/security", "cms", "-D", "-i", args.profile])
        profile = plistlib.loads(raw)
    # Installer identities are not code-signing identities. Query the basic policy.
    listing = sp.check_output(["/usr/bin/security", "find-identity", "-v", "-p", "basic"], text=True)
    options, missing = export_settings(cfg, profile, certificate_names(listing, cfg["signingTeam"]),
                                       dt.datetime.now(dt.timezone.utc).replace(tzinfo=None))
    holds = []
    if args.rehearsal:
        holds.append("演练标识只供本地归档")
    if status:
        holds.append("检查表有未通过项，见 audit/checks.md")
    if not settings["D_SUPPORT_URL"] or not settings["D_PRIVACY_URL"]:
        holds.append("商店材料缺少支持或隐私网址")
    if settings["D_USES_NON_EXEMPT_ENCRYPTION"] not in ("YES", "NO"):
        holds.append("加密申报值未定")
    result = {"source": sha, "archive": archive, "auditExit": status, "rehearsal": args.rehearsal,
              "distribution": missing, "holds": holds, "exported": False}
    record = delivery / "export.json"
    record.write_text(json.dumps(result, ensure_ascii=False, indent=2) + "\n")
    if missing or holds:
        print("已停止本地导出", *missing, *holds, sep="\n- ", file=sys.stderr)
        if missing:
            print("在 Apple Developer 的 Certificates, Identifiers & Profiles 办理。详见 docs/release/archive.md。",
                  file=sys.stderr)
        return NEEDS_DISTRIBUTION if missing else 1
    options_path = delivery / "ExportOptions.plist"
    options_path.write_bytes(plistlib.dumps(options))
    sp.run(["xcodebuild", "-exportArchive", "-archivePath", archive, "-exportPath", delivery / "export",
            "-exportOptionsPlist", options_path], check=True, cwd=ROOT)
    result["exported"] = True
    record.write_text(json.dumps(result, ensure_ascii=False, indent=2) + "\n")
    return 0


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--config", type=Path, required=True, help="现有七引擎发行构建配置")
    parser.add_argument("--output", type=Path, required=True, help="全新的外盘目录")
    parser.add_argument("--evidence", type=Path, help="同一归档的运行与隐私回执。复核且不重复构建")
    parser.add_argument("--profile", type=Path, help="已安装的 Mac App Store 分发描述文件路径")
    parser.add_argument("--rehearsal", action="store_true", help="仅用独立虚拟标识生成开发签名归档")
    try:
        return run(parser.parse_args())
    except (OSError, KeyError, ValueError, sp.CalledProcessError, plistlib.InvalidFileException) as exc:
        print(f"未完成归档或导出，{exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
