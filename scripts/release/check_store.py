#!/usr/bin/env python3
"""D-RC-01 C4. Offline, read-only inspection of a signed App or xcarchive.

Use a fresh output directory per observation. Optional evidence.json there
contains Lead's observations bound to inventorySHA256. Never launch the App.
"""
from __future__ import annotations

import argparse
import ast
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import plistlib
import re
import stat
import subprocess
import sys
from urllib.parse import urlsplit
from xml.parsers.expat import ExpatError


SCRIPTS = Path(__file__).resolve().parents[1]
ROOT = SCRIPTS.parent
RESOURCES = "Contents/Resources/"
ENGINES = RESOURCES + "Engines/"
CATALOG = RESOURCES + "UI_DWorkbench.bundle/Contents/Resources/release-model-catalog.json"
MACH = {bytes.fromhex(x) for x in (
    "cafebabe", "bebafeca", "cafebabf", "bfbafeca", "cffaedfe", "cefaedfe", "feedfacf", "feedface"
)}
TITLES = (
    "签名、沙盒与权限", "仅 arm64", "非公开接口静态扫描", "权重、测试内容与 FFmpeg",
    "下载清单和读取方式", "应用信息、版本和本地化", "隐私清单与调用线索",
    "应用与项目图标", "隐私说明和联系方式", "运行前后安装目录",
)
ACCOUNT = [
    "用正式团队、分发证书和描述文件重签导出，核对商店登记的标识和打赏商品。",
    "用苹果验证器复核非公开接口与归档隐私报告，提交加密申报并确认审核结果。",
]


class Check:
    def __init__(self, number):
        self.number = number
        self.errors = []
        self.notes = []
        self.evidence = {}
        self.tool_error = False

    def require(self, condition, failure):
        if not condition:
            self.errors.append(failure)

    def result(self):
        self.require(self.evidence, "无检查证据")
        return dict(id=self.number, title=TITLES[self.number - 1],
                    status="不通过" if self.errors else "通过",
                    errors=self.errors, notes=self.notes, evidence=self.evidence)


def unique(pairs):
    values = {}
    for key, value in pairs:
        if key in values:
            raise ValueError(f"重复字段 {key}")
        values[key] = value
    return values


def read_json(path):
    if path.is_symlink() or not path.is_file():
        raise ValueError(f"需要普通文件 {path.name}")
    return json.loads(path.read_bytes(), object_pairs_hook=unique)


def write_new(path, data):
    with path.open("xb") as stream:
        stream.write(data)
        stream.flush()
        os.fsync(stream.fileno())


def encoded(value):
    return (json.dumps(value, ensure_ascii=False, sort_keys=True, indent=2) + "\n").encode()


def gate(name):
    spec = importlib.util.spec_from_file_location(name, SCRIPTS / (name + ".py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def application(archive):
    if archive.is_symlink() or not archive.is_dir():
        raise ValueError("归档目录无效")
    if archive.suffix == ".app":
        return archive
    directory = archive
    for part in ("Products", "Applications"):
        directory /= part
        if directory.is_symlink() or not directory.is_dir():
            raise ValueError("归档缺少普通目录 Products/Applications")
    apps = [x for x in directory.iterdir() if x.suffix.lower() == ".app"]
    if len(apps) != 1 or apps[0].is_symlink() or not apps[0].is_dir():
        raise ValueError("归档需要且只能有一个应用")
    return apps[0]


TEST_MARKERS = (
    "d.localtest.tip.", "D_LOCAL_TEST_TIP_", "D_STOREKIT_LOCAL_TEST", "D_STOREKIT_TESTS",
    "D_STOREKIT_TEST_HOST", "XCTestCase", "XCTest.framework", "StoreKitTest.framework",
    "D_REVIEW_SERVICES_ADMITTED", "D_REVIEW_READY", "review-runtime.json",
)
NEEDLES = {word.encode(codec): word for word in TEST_MARKERS
           for codec in ("ascii", "utf-16-le", "utf-16-be")}
OVERLAP = max(map(len, NEEDLES)) - 1
TEST_FILE = re.compile(
    r"(?i)(?:\.(?:xctest(?:\.dsym)?|xctestplan|xctestrun|storekit)$|"
    r"(?:^|/)(?:XCTest|StoreKitTest)\.framework$|"
    r"(?:^|/)(?:tests?/.*|test_[^/]*|[^/]+_test|test)\.(?:pyc?|swift|m|mm|c|cpp|sh)$|"
    r"[^/]*Tests?\.(?:swift|m|mm)$)"
)


def fingerprint(path, info):
    digest = hashlib.sha256()
    markers = set()
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW), "rb") as stream:
        if not os.path.samestat(os.fstat(stream.fileno()), info):
            raise ValueError("扫描期间文件被替换")
        head = stream.peek(32)[:32]
        tail = b""
        while block := stream.read(1024 * 1024):
            digest.update(block)
            window = tail + block
            markers.update(label for pattern, label in NEEDLES.items() if pattern in window)
            tail = window[-OVERLAP:]
        current = os.fstat(stream.fileno())
        if (info.st_size, info.st_ctime_ns) != (current.st_size, current.st_ctime_ns):
            raise ValueError("扫描期间文件变化")
    return digest.hexdigest(), head, sorted(markers)


# Two functions in SciPy's public statistics API. Importing scipy.stats
# requires both modules. Any other path, bytes or marker remains a failure.
STATISTICAL_METHODS = {
    ENGINES + "SingingEngine.dengine/python/lib/python3.12/site-packages/scipy/stats/" + name: digest
    for name, digest in (
        ("_bws_test.py", "db27eaa71f6d95ba2d8d3049b01778a8e00addfa6150337727a39ed404be7fe8"),
        ("_page_trend_test.py", "a3917f599e87d9ca6424939296485ef6814e3c550b1dbcaf4d2f013cbaa060d8"),
    )
}


def inventory(app):
    entries, native, tests = {}, {}, {}
    unsafe = []

    def visit(path):
        rel = path.relative_to(app).as_posix()
        info = path.lstat()
        mode = info.st_mode
        row = entries[rel] = dict(mode=stat.S_IMODE(mode), mtimeNS=info.st_mtime_ns)
        if TEST_FILE.search(rel):
            tests[rel] = ["测试路径"]
        if stat.S_ISLNK(mode):
            target = os.readlink(path)
            row.update(kind="link", target=target, sha256=hashlib.sha256(os.fsencode(target)).hexdigest())
            try:
                if os.path.isabs(target) or not path.resolve(strict=True).is_relative_to(app):
                    unsafe.append(rel)
            except (OSError, RuntimeError):
                unsafe.append(rel)
        elif stat.S_ISDIR(mode):
            row.update(kind="directory")
            for child in sorted(path.iterdir()):
                visit(child)
        elif stat.S_ISREG(mode):
            digest, head, markers = fingerprint(path, info)
            row.update(kind="file", size=info.st_size, sha256=digest)
            if STATISTICAL_METHODS.get(rel) == digest:
                tests.pop(rel, None)
            if head[:4] in MACH:
                native[rel] = head
            if markers:
                tests.setdefault(rel, []).extend(markers)
        else:
            unsafe.append(rel)
            row.update(kind="special", type=stat.S_IFMT(mode))

    visit(app)
    return dict(schemaVersion=1, application=app.name, entries=entries), native, tests, unsafe


class ToolError(RuntimeError):
    """A missing or stalled inspection tool is not a finding about the App."""


def run(tool, *args):
    try:
        result = subprocess.run(["/usr/bin/" + tool, *args], capture_output=True,
                                stdin=subprocess.DEVNULL, timeout=90, check=False,
                                env={**os.environ, "LC_ALL": "C", "PATH": "/usr/bin:/bin"})
    except (OSError, subprocess.TimeoutExpired) as error:
        raise ToolError(f"{tool} {error}") from error
    if result.returncode:
        raise ValueError(f"{tool} ({result.returncode}) " + result.stderr.decode(errors="replace")[:400])
    return result


def plist(path):
    try:
        value = plistlib.loads(path.read_bytes())
    except plistlib.InvalidFileException:
        if path.suffix != ".strings":
            raise
        value = plistlib.loads(run("plutil", "-convert", "xml1", "-o", "-", path).stdout)
    if not isinstance(value, dict):
        raise ValueError(f"{path.name} 须为字典")
    return value


def text(value):
    return isinstance(value, str) and bool(value.strip()) and "$(" not in value and "${" not in value


def main_path(info):
    name = info.get("CFBundleExecutable")
    if not text(name) or "/" in name or name in (".", ".."):
        raise ValueError("CFBundleExecutable 无效")
    return "Contents/MacOS/" + name


def document_settings():
    # Load inside the ordinary check boundary. A bad source projection is a
    # scanner error, not a failed app inspection or an import-time traceback.
    try:
        return gate("project-document-settings").checked()
    except (ImportError, OSError, SyntaxError, ValueError) as error:
        raise ToolError(f"项目文件标识检查失败：{error}") from error


def project(info, settings=None):
    settings = document_settings() if settings is None else settings
    return next((row for row in info.get("CFBundleDocumentTypes", [])
                 if settings["D_DPROJECT_TYPE"] in row.get("LSItemContentTypes", [])), {})


USAGE = {"NSMicrophoneUsageDescription", "NSSpeechRecognitionUsageDescription",
         "NSRemovableVolumesUsageDescription"}
CONTACT = ("DSupportEmail", "DSupportURL", "DPrivacyURL")
VERSION = re.compile(r"[0-9]+(?:\.[0-9]+){0,2}")


def check_info(check, app, info, config, native):
    check.evidence["info"] = {k: info.get(k) for k in (
        "CFBundleIdentifier", "CFBundleExecutable", "CFBundleDisplayName", "CFBundleVersion",
        "CFBundleShortVersionString", "LSMinimumSystemVersion", "ITSAppUsesNonExemptEncryption",
    )}
    check.require(main_path(info) in native, "主程序缺失或不是 Mach-O")
    for key in USAGE | {"CFBundleName", "CFBundleDisplayName", "NSHumanReadableCopyright"}:
        check.require(text(info.get(key)), f"{key} 需要配置")
    for key in ("CFBundleVersion", "CFBundleShortVersionString", "LSMinimumSystemVersion"):
        check.require(text(info.get(key)) and VERSION.fullmatch(info[key]), f"{key} 须为一至三段整数")
    check.require(re.fullmatch(r"[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+", info.get("CFBundleIdentifier", "")),
                  "CFBundleIdentifier 无效")
    check.require(info.get("CFBundlePackageType") == "APPL", "应用类型错误")
    check.require(info.get("LSApplicationCategoryType") == "public.app-category.graphics-design", "商店类别错误")
    check.require(info.get("SKIncludeConsumableInAppPurchaseHistory") is True, "缺少消耗型购买历史设置")
    check.require(type(info.get("ITSAppUsesNonExemptEncryption")) is bool,
                  "ITSAppUsesNonExemptEncryption 需要确认并配置布尔值")
    for key in ("DSourceCommit", "DDeliveryCommit", "DDeliveryChannel", "DReviewLaunchMode",
                "DProductInputSHA256", "DResourceManifestSHA256", "DBuildConfiguration"):
        check.require(key not in info, f"残留试用标记 {key}")
    check.require(info.get("CFBundleDisplayName") != "D 最新版", "残留试用名称")
    settings = document_settings()
    doc = project(info, settings)
    check.require(doc.get("CFBundleTypeRole") == "Editor" and doc.get("LSHandlerRank") == "Owner"
                  and text(doc.get("CFBundleTypeName")), "项目须声明 Editor、Owner 和名称")
    check.require(any(row.get("UTTypeIdentifier") == settings["D_DPROJECT_TYPE"]
                      and "com.apple.package" in row.get("UTTypeConformsTo", [])
                      and row.get("UTTypeTagSpecification", {}).get("public.filename-extension") == [settings["D_DPROJECT_EXTENSION"]]
                      for row in info.get("UTExportedTypeDeclarations", [])), "项目类型或扩展名不符")
    for setting, key in (("D_RELEASE_BUNDLE_ID", "CFBundleIdentifier"),
                         ("D_DISPLAY_NAME", "CFBundleDisplayName"),
                         ("D_PRODUCT_FILE_NAME", "CFBundleExecutable"),
                         ("D_COPYRIGHT", "NSHumanReadableCopyright"),
                         ("PRODUCT_BUNDLE_IDENTIFIER", "CFBundleIdentifier"),
                         ("INFOPLIST_KEY_CFBundleDisplayName", "CFBundleDisplayName"),
                         ("D_SUPPORT_EMAIL", "DSupportEmail"), ("D_SUPPORT_URL", "DSupportURL"),
                         ("D_PRIVACY_URL", "DPrivacyURL"), *((k, k) for k in CONTACT)):
        if setting in config and text(config[setting]):
            check.require(config[setting] == info.get(key), f"{setting} 与归档不符")
    keys = check.evidence["localizedKeys"] = {}
    for language in ("zh-Hans", "en"):
        strings = plist(app / RESOURCES / f"{language}.lproj/InfoPlist.strings")
        keys[language] = sorted(strings)
        check.require(USAGE | {doc.get("CFBundleTypeName")} <= strings.keys()
                      and all(map(text, strings.values())), f"{language} 权限或项目名称缺失")
    check.require(keys["en"] == keys["zh-Hans"], "两种语言的 InfoPlist.strings 键不一致")
    check.notes.append(f"版本 {info.get('CFBundleShortVersionString')} ({info.get('CFBundleVersion')})，"
                       f"中文 {len(keys['zh-Hans'])} 项，英文 {len(keys['en'])} 项。")


def check_icons(check, app, info):
    check.notes.append("分别检查 CFBundleIconFile 与项目 CFBundleTypeIconFile 对应的 icns 资源。")
    for key, parent in (("CFBundleIconFile", info), ("CFBundleTypeIconFile", project(info))):
        name = parent.get(key)
        check.evidence[key] = name
        if not text(name) or "/" in name or name in (".", ".."):
            check.errors.append(f"{key} 未配置")
            continue
        path = app / RESOURCES / (name if name.endswith(".icns") else name + ".icns")
        if not path.is_file() or path.is_symlink():
            check.errors.append(f"{key} 缺少 {path.name}")
            continue
        with path.open("rb") as stream:
            head = stream.read(16)
        size = path.stat().st_size
        check.require(head[:4] == b"icns" and int.from_bytes(head[4:8], "big") == size
                      and 8 < int.from_bytes(head[12:16], "big") <= size - 8, f"{key} 图标容器无效")


# D-CLOSE-03 §7, store/suspects.json. Exact symbols only.
PUBLIC = {
    "_CGSizeZero": "CoreGraphics 公开常量 CGSizeZero",
    "_OBJC_CLASS_$__TtCs12_SwiftObject": "Swift 运行时 SwiftObject 基类",
    "_OBJC_METACLASS_$__TtCs12_SwiftObject": "Swift 运行时 SwiftObject 元类",
# D-RC-01, macOS 27.3 SDK arm64e-macos exports. Public re-exports
# also checked against the named public headers. No prefix exemptions.
    "_OBJC_CLASS_$_AVAsset": "AVFoundation.tbd + AVAsset.h",
    "_OBJC_CLASS_$_AVAssetImageGenerator": "AVFoundation.tbd + AVAssetImageGenerator.h",
    "_OBJC_CLASS_$_AVAssetReader": "AVFoundation.tbd + AVAssetReader.h",
    "_OBJC_CLASS_$_AVAssetReaderTrackOutput": "AVFoundation.tbd + AVAssetReaderOutput.h",
    "_OBJC_CLASS_$_AVAssetTrack": "AVFoundation.tbd + AVAssetTrack.h",
    "_OBJC_CLASS_$_AVAssetWriter": "AVFoundation.tbd + AVAssetWriter.h",
    "_OBJC_CLASS_$_AVAssetWriterInput": "AVFoundation.tbd + AVAssetWriterInput.h",
    "_OBJC_CLASS_$_AVAudioApplication": "AVFAudio.tbd",
    "_OBJC_CLASS_$_AVAudioConverter": "AVFAudio.tbd",
    "_OBJC_CLASS_$_AVAudioEngine": "AVFAudio.tbd",
    "_OBJC_CLASS_$_AVAudioFile": "AVFAudio.tbd",
    "_OBJC_CLASS_$_AVAudioFormat": "AVFAudio.tbd",
    "_OBJC_CLASS_$_AVAudioPCMBuffer": "AVFAudio.tbd",
    "_OBJC_CLASS_$_AVAudioPlayerNode": "AVFAudio.tbd",
    "_OBJC_CLASS_$_AVPlayer": "AVFoundation.tbd + AVPlayer.h",
    "_OBJC_CLASS_$_AVPlayerItem": "AVFoundation.tbd + AVPlayerItem.h",
    "_OBJC_CLASS_$_AVPlayerView": "AVKit.tbd",
    "_OBJC_CLASS_$_AVSpeechSynthesisVoice": "AVFAudio.tbd",
    "_OBJC_CLASS_$_AVSpeechSynthesizer": "AVFAudio.tbd",
    "_OBJC_CLASS_$_AVSpeechUtterance": "AVFAudio.tbd",
    "_OBJC_CLASS_$_AVURLAsset": "AVFoundation.tbd + AVAsset.h",
    "_OBJC_CLASS_$_CABasicAnimation": "QuartzCore.tbd",
    "_OBJC_CLASS_$_CAGradientLayer": "QuartzCore.tbd",
    "_OBJC_CLASS_$_CALayer": "QuartzCore.tbd",
    "_OBJC_CLASS_$_CATransaction": "QuartzCore.tbd",
    "_OBJC_CLASS_$_CIColor": "CoreImage.tbd",
    "_OBJC_CLASS_$_CIContext": "CoreImage.tbd",
    "_OBJC_CLASS_$_CIFilter": "CoreImage.tbd",
    "_OBJC_CLASS_$_CIImage": "CoreImage.tbd",
    "_OBJC_CLASS_$_CIVector": "CoreImage.tbd",
    "_OBJC_CLASS_$_JSContext": "JavaScriptCore.tbd",
    "_OBJC_CLASS_$_MLComputePlan": "CoreML.tbd",
    "_OBJC_CLASS_$_MLDictionaryFeatureProvider": "CoreML.tbd",
    "_OBJC_CLASS_$_MLFeatureDescription": "CoreML.tbd",
    "_OBJC_CLASS_$_MLFeatureValue": "CoreML.tbd",
    "_OBJC_CLASS_$_MLModel": "CoreML.tbd",
    "_OBJC_CLASS_$_MLModelConfiguration": "CoreML.tbd",
    "_OBJC_CLASS_$_MLMultiArray": "CoreML.tbd",
    "_OBJC_CLASS_$_MLPredictionOptions": "CoreML.tbd",
    "_OBJC_CLASS_$_MPSCommandBuffer": "MetalPerformanceShaders.tbd",
    "_OBJC_CLASS_$_MPSGraph": "MetalPerformanceShadersGraph.tbd",
    "_OBJC_CLASS_$_MPSGraphCompilationDescriptor": "MetalPerformanceShadersGraph.tbd",
    "_OBJC_CLASS_$_MPSGraphConvolution2DOpDescriptor": "MetalPerformanceShadersGraph.tbd",
    "_OBJC_CLASS_$_MPSGraphConvolution3DOpDescriptor": "MetalPerformanceShadersGraph.tbd",
    "_OBJC_CLASS_$_MPSGraphDepthwiseConvolution3DOpDescriptor": "MetalPerformanceShadersGraph.tbd",
    "_OBJC_CLASS_$_MPSGraphExecutionDescriptor": "MetalPerformanceShadersGraph.tbd",
    "_OBJC_CLASS_$_MPSGraphFFTDescriptor": "MetalPerformanceShadersGraph.tbd",
    "_OBJC_CLASS_$_MPSGraphLSTMDescriptor": "MetalPerformanceShadersGraph.tbd",
    "_OBJC_CLASS_$_MPSGraphPooling2DOpDescriptor": "MetalPerformanceShadersGraph.tbd",
    "_OBJC_CLASS_$_MPSGraphRandomOpDescriptor": "MetalPerformanceShadersGraph.tbd",
    "_OBJC_CLASS_$_MPSGraphTensorData": "MetalPerformanceShadersGraph.tbd",
    "_OBJC_CLASS_$_MPSMatrix": "MetalPerformanceShaders.tbd",
    "_OBJC_CLASS_$_MPSMatrixDecompositionLU": "MetalPerformanceShaders.tbd",
    "_OBJC_CLASS_$_MPSMatrixDescriptor": "MetalPerformanceShaders.tbd",
    "_OBJC_CLASS_$_MPSMatrixSolveLU": "MetalPerformanceShaders.tbd",
    "_OBJC_CLASS_$_MPSMatrixSolveTriangular": "MetalPerformanceShaders.tbd",
    "_OBJC_CLASS_$_MPSNDArray": "MetalPerformanceShaders.tbd",
    "_OBJC_CLASS_$_MPSNDArrayDescriptor": "MetalPerformanceShaders.tbd",
    "_OBJC_CLASS_$_MPSNDArrayIdentity": "MetalPerformanceShaders.tbd",
    "_OBJC_CLASS_$_MPSNDArrayMatrixMultiplication": "MetalPerformanceShaders.tbd",
    "_OBJC_CLASS_$_MTLCaptureDescriptor": "Metal.tbd",
    "_OBJC_CLASS_$_MTLCaptureManager": "Metal.tbd",
    "_OBJC_CLASS_$_MTLCompileOptions": "Metal.tbd",
    "_OBJC_CLASS_$_MTLComputePassDescriptor": "Metal.tbd",
    "_OBJC_CLASS_$_MTLComputePipelineDescriptor": "Metal.tbd",
    "_OBJC_CLASS_$_MTLCounterSampleBufferDescriptor": "Metal.tbd",
    "_OBJC_CLASS_$_MTLHeapDescriptor": "Metal.tbd",
    "_OBJC_CLASS_$_MTLIndirectCommandBufferDescriptor": "Metal.tbd",
    "_OBJC_CLASS_$_MTLResidencySetDescriptor": "Metal.tbd",
    "_OBJC_CLASS_$_MTLSharedEventListener": "Metal.tbd",
    "_OBJC_CLASS_$_MTLTextureDescriptor": "Metal.tbd",
    "_OBJC_CLASS_$_NLTokenizer": "NaturalLanguage.tbd",
    "_OBJC_CLASS_$_NSAccessibilityCustomAction": "AppKit.tbd",
    "_OBJC_CLASS_$_NSAlert": "AppKit.tbd",
    "_OBJC_CLASS_$_NSAnimationContext": "AppKit.tbd",
    "_OBJC_CLASS_$_NSAppearance": "AppKit.tbd",
    "_OBJC_CLASS_$_NSAppleEventDescriptor": "Foundation.tbd",
    "_OBJC_CLASS_$_NSAppleEventManager": "Foundation.tbd",
    "_OBJC_CLASS_$_NSAppleScript": "Foundation.tbd",
    "_OBJC_CLASS_$_NSApplication": "AppKit.tbd",
    "_OBJC_CLASS_$_NSArray": "CoreFoundation.tbd",
    "_OBJC_CLASS_$_NSAssertionHandler": "Foundation.tbd",
    "_OBJC_CLASS_$_NSAttributedString": "Foundation.tbd",
    "_OBJC_CLASS_$_NSAutoreleasePool": "Foundation.tbd",
    "_OBJC_CLASS_$_NSBezierPath": "AppKit.tbd",
    "_OBJC_CLASS_$_NSBitmapImageRep": "AppKit.tbd",
    "_OBJC_CLASS_$_NSBox": "AppKit.tbd",
    "_OBJC_CLASS_$_NSBundle": "Foundation.tbd",
    "_OBJC_CLASS_$_NSButton": "AppKit.tbd",
    "_OBJC_CLASS_$_NSByteCountFormatter": "Foundation.tbd",
    "_OBJC_CLASS_$_NSCharacterSet": "Foundation.tbd",
    "_OBJC_CLASS_$_NSClipView": "AppKit.tbd",
    "_OBJC_CLASS_$_NSColor": "AppKit.tbd",
    "_OBJC_CLASS_$_NSColorList": "AppKit.tbd",
    "_OBJC_CLASS_$_NSColorPanel": "AppKit.tbd",
    "_OBJC_CLASS_$_NSColorSpace": "AppKit.tbd",
    "_OBJC_CLASS_$_NSConstantArray": "CoreFoundation.tbd",
    "_OBJC_CLASS_$_NSConstantDictionary": "CoreFoundation.tbd",
    "_OBJC_CLASS_$_NSConstantIntegerNumber": "Foundation.tbd",
    "_OBJC_CLASS_$_NSControl": "AppKit.tbd",
    "_OBJC_CLASS_$_NSCursor": "AppKit.tbd",
    "_OBJC_CLASS_$_NSData": "CoreFoundation.tbd",
    "_OBJC_CLASS_$_NSDate": "CoreFoundation.tbd",
    "_OBJC_CLASS_$_NSDateFormatter": "Foundation.tbd",
    "_OBJC_CLASS_$_NSDecimalNumber": "Foundation.tbd",
    "_OBJC_CLASS_$_NSDictionary": "CoreFoundation.tbd",
    "_OBJC_CLASS_$_NSDimension": "Foundation.tbd",
    "_OBJC_CLASS_$_NSDraggingItem": "AppKit.tbd",
    "_OBJC_CLASS_$_NSError": "Foundation.tbd",
    "_OBJC_CLASS_$_NSEvent": "AppKit.tbd",
    "_OBJC_CLASS_$_NSException": "CoreFoundation.tbd",
    "_OBJC_CLASS_$_NSFileHandle": "Foundation.tbd",
    "_OBJC_CLASS_$_NSFileManager": "Foundation.tbd",
    "_OBJC_CLASS_$_NSFilePromiseReceiver": "AppKit.tbd",
    "_OBJC_CLASS_$_NSFont": "AppKit.tbd + NSFont.h",
    "_OBJC_CLASS_$_NSFontManager": "AppKit.tbd",
    "_OBJC_CLASS_$_NSFontPanel": "AppKit.tbd",
    "_OBJC_CLASS_$_NSGestureRecognizer": "AppKit.tbd",
    "_OBJC_CLASS_$_NSGlassEffectView": "AppKit.tbd",
    "_OBJC_CLASS_$_NSGraphicsContext": "AppKit.tbd",
    "_OBJC_CLASS_$_NSHTTPURLResponse": "Foundation.tbd",
    "_OBJC_CLASS_$_NSHashTable": "Foundation.tbd",
    "_OBJC_CLASS_$_NSISO8601DateFormatter": "Foundation.tbd",
    "_OBJC_CLASS_$_NSImage": "AppKit.tbd",
    "_OBJC_CLASS_$_NSImageSymbolConfiguration": "AppKit.tbd",
    "_OBJC_CLASS_$_NSItemProvider": "Foundation.tbd",
    "_OBJC_CLASS_$_NSJSONSerialization": "Foundation.tbd",
    "_OBJC_CLASS_$_NSLayoutManager": "AppKit.tbd + NSLayoutManager.h",
    "_OBJC_CLASS_$_NSLock": "Foundation.tbd",
    "_OBJC_CLASS_$_NSMapTable": "Foundation.tbd",
    "_OBJC_CLASS_$_NSMenu": "AppKit.tbd",
    "_OBJC_CLASS_$_NSMenuItem": "AppKit.tbd",
    "_OBJC_CLASS_$_NSMutableArray": "CoreFoundation.tbd",
    "_OBJC_CLASS_$_NSMutableAttributedString": "Foundation.tbd",
    "_OBJC_CLASS_$_NSMutableData": "CoreFoundation.tbd",
    "_OBJC_CLASS_$_NSMutableDictionary": "CoreFoundation.tbd",
    "_OBJC_CLASS_$_NSMutableParagraphStyle": "AppKit.tbd + NSParagraphStyle.h",
    "_OBJC_CLASS_$_NSMutableString": "Foundation.tbd",
    "_OBJC_CLASS_$_NSNotificationCenter": "Foundation.tbd",
    "_OBJC_CLASS_$_NSNull": "CoreFoundation.tbd",
    "_OBJC_CLASS_$_NSNumber": "Foundation.tbd",
    "_OBJC_CLASS_$_NSObject": "libobjc.A.tbd",
    "_OBJC_CLASS_$_NSOpenPanel": "AppKit.tbd",
    "_OBJC_CLASS_$_NSOperationQueue": "Foundation.tbd",
    "_OBJC_CLASS_$_NSPanel": "AppKit.tbd",
    "_OBJC_CLASS_$_NSPasteboard": "AppKit.tbd",
    "_OBJC_CLASS_$_NSPasteboardItem": "AppKit.tbd",
    "_OBJC_CLASS_$_NSPipe": "Foundation.tbd",
    "_OBJC_CLASS_$_NSPopUpButton": "AppKit.tbd",
    "_OBJC_CLASS_$_NSPrintInfo": "AppKit.tbd",
    "_OBJC_CLASS_$_NSPrintPanel": "AppKit.tbd",
    "_OBJC_CLASS_$_NSProcessInfo": "Foundation.tbd",
    "_OBJC_CLASS_$_NSProgress": "Foundation.tbd",
    "_OBJC_CLASS_$_NSRecursiveLock": "Foundation.tbd",
    "_OBJC_CLASS_$_NSRegularExpression": "Foundation.tbd",
    "_OBJC_CLASS_$_NSRunLoop": "CoreFoundation.tbd",
    "_OBJC_CLASS_$_NSRunningApplication": "AppKit.tbd",
    "_OBJC_CLASS_$_NSSavePanel": "AppKit.tbd",
    "_OBJC_CLASS_$_NSScanner": "Foundation.tbd",
    "_OBJC_CLASS_$_NSScreen": "AppKit.tbd",
    "_OBJC_CLASS_$_NSScrollView": "AppKit.tbd",
    "_OBJC_CLASS_$_NSScroller": "AppKit.tbd",
    "_OBJC_CLASS_$_NSSegmentedCell": "AppKit.tbd",
    "_OBJC_CLASS_$_NSSegmentedControl": "AppKit.tbd",
    "_OBJC_CLASS_$_NSSet": "CoreFoundation.tbd",
    "_OBJC_CLASS_$_NSSlider": "AppKit.tbd",
    "_OBJC_CLASS_$_NSSound": "AppKit.tbd",
    "_OBJC_CLASS_$_NSStackView": "AppKit.tbd",
    "_OBJC_CLASS_$_NSStatusBar": "AppKit.tbd",
    "_OBJC_CLASS_$_NSString": "Foundation.tbd",
    "_OBJC_CLASS_$_NSTableView": "AppKit.tbd",
    "_OBJC_CLASS_$_NSTask": "Foundation.tbd",
    "_OBJC_CLASS_$_NSTextAttachment": "AppKit.tbd + NSTextAttachment.h",
    "_OBJC_CLASS_$_NSTextAttachmentViewProvider": "AppKit.tbd + NSTextAttachment.h",
    "_OBJC_CLASS_$_NSTextCheckingResult": "Foundation.tbd",
    "_OBJC_CLASS_$_NSTextContainer": "AppKit.tbd + NSTextContainer.h",
    "_OBJC_CLASS_$_NSTextField": "AppKit.tbd",
    "_OBJC_CLASS_$_NSTextStorage": "AppKit.tbd + NSTextStorage.h",
    "_OBJC_CLASS_$_NSTextView": "AppKit.tbd",
    "_OBJC_CLASS_$_NSThread": "Foundation.tbd",
    "_OBJC_CLASS_$_NSTimer": "CoreFoundation.tbd",
    "_OBJC_CLASS_$_NSToolbar": "AppKit.tbd",
    "_OBJC_CLASS_$_NSTrackingArea": "AppKit.tbd",
    "_OBJC_CLASS_$_NSURL": "CoreFoundation.tbd",
    "_OBJC_CLASS_$_NSURLSession": "Foundation.tbd",
    "_OBJC_CLASS_$_NSURLSessionConfiguration": "Foundation.tbd",
    "_OBJC_CLASS_$_NSURLSessionTask": "Foundation.tbd",
    "_OBJC_CLASS_$_NSUndoManager": "Foundation.tbd",
    "_OBJC_CLASS_$_NSUnitDuration": "Foundation.tbd",
    "_OBJC_CLASS_$_NSUnitLength": "Foundation.tbd",
    "_OBJC_CLASS_$_NSUnitMass": "Foundation.tbd",
    "_OBJC_CLASS_$_NSUnitTemperature": "Foundation.tbd",
    "_OBJC_CLASS_$_NSUserDefaults": "CoreFoundation.tbd",
    "_OBJC_CLASS_$_NSValue": "Foundation.tbd",
    "_OBJC_CLASS_$_NSView": "AppKit.tbd",
    "_OBJC_CLASS_$_NSWindow": "AppKit.tbd",
    "_OBJC_CLASS_$_NSWorkspace": "AppKit.tbd",
    "_OBJC_CLASS_$_NSXMLDocument": "Foundation.tbd",
    "_OBJC_CLASS_$_NSXMLElement": "Foundation.tbd",
    "_OBJC_CLASS_$_NSXMLNode": "Foundation.tbd",
    "_OBJC_CLASS_$_NSXMLParser": "Foundation.tbd",
    "_OBJC_CLASS_$_OS_dispatch_queue": "libdispatch.tbd",
    "_OBJC_CLASS_$_OS_dispatch_source": "libdispatch.tbd",
    "_OBJC_CLASS_$_PDFDocument": "PDFKit.tbd",
    "_OBJC_CLASS_$_SFSpeechRecognizer": "Speech.tbd",
    "_OBJC_CLASS_$_SFSpeechURLRecognitionRequest": "Speech.tbd",
    "_OBJC_CLASS_$_UTType": "UniformTypeIdentifiers.tbd",
    "_OBJC_CLASS_$_VNImageRequestHandler": "Vision.tbd",
    "_OBJC_CLASS_$_VNRecognizeTextRequest": "Vision.tbd",
    "_OBJC_CLASS_$_VNRecognizedText": "Vision.tbd",
    "_OBJC_CLASS_$_VNRecognizedTextObservation": "Vision.tbd",
    "_OBJC_CLASS_$_VNRequest": "Vision.tbd",
    "_OBJC_CLASS_$_WKContentRuleListStore": "WebKit.tbd",
    "_OBJC_CLASS_$_WKUserScript": "WebKit.tbd",
    "_OBJC_CLASS_$_WKWebView": "WebKit.tbd",
    "_OBJC_CLASS_$_WKWebViewConfiguration": "WebKit.tbd",
    "_OBJC_CLASS_$_WKWebsiteDataStore": "WebKit.tbd",
    "_OBJC_METACLASS_$_NSApplication": "AppKit.tbd",
    "_OBJC_METACLASS_$_NSButton": "AppKit.tbd",
    "_OBJC_METACLASS_$_NSGestureRecognizer": "AppKit.tbd",
    "_OBJC_METACLASS_$_NSMenu": "AppKit.tbd",
    "_OBJC_METACLASS_$_NSObject": "libobjc.A.tbd",
    "_OBJC_METACLASS_$_NSPanel": "AppKit.tbd",
    "_OBJC_METACLASS_$_NSScrollView": "AppKit.tbd",
    "_OBJC_METACLASS_$_NSScroller": "AppKit.tbd",
    "_OBJC_METACLASS_$_NSSegmentedCell": "AppKit.tbd",
    "_OBJC_METACLASS_$_NSSegmentedControl": "AppKit.tbd",
    "_OBJC_METACLASS_$_NSSlider": "AppKit.tbd",
    "_OBJC_METACLASS_$_NSString": "Foundation.tbd",
    "_OBJC_METACLASS_$_NSTextAttachment": "AppKit.tbd + NSTextAttachment.h",
    "_OBJC_METACLASS_$_NSTextAttachmentViewProvider": "AppKit.tbd + NSTextAttachment.h",
    "_OBJC_METACLASS_$_NSTextField": "AppKit.tbd",
    "_OBJC_METACLASS_$_NSTextView": "AppKit.tbd",
    "_OBJC_METACLASS_$_NSThread": "Foundation.tbd",
    "_OBJC_METACLASS_$_NSView": "AppKit.tbd",
    "_OBJC_METACLASS_$_NSWindow": "AppKit.tbd",
}
PRIVATE = re.compile(
    r"^_(?:CGS|SLS|_?LS[A-Z]|_?NS[A-Z].*Private|_?AXUI|sandbox_(?:init|extension)|"
    r"_CF[A-Z]|OBJC_(?:CLASS|METACLASS)_\$_)"
)
REASONS = {
    "UserDefaults": (r"NSUserDefaults|CFPreferences", {"CA92.1"}),
    "FileTimestamp": (r"_[fl]?stat(?:64|at)?(?:$|\$)|attrlist|URL(?:ContentModification|Creation)Date|"
                      r"NSFile(?:Creation|Modification)Date", {"C617.1", "3B52.1"}),
    "SystemBootTime": (r"mach_absolute_time|systemUptime", {"35F9.1"}),
    "DiskSpace": (r"statv?fs|volumeAvailable|systemFreeSize", {"E174.1", "85F4.1"}),
    "ActiveKeyboards": (r"activeInputModes", set()),
}
HELPER = {"com.apple.security.app-sandbox": True, "com.apple.security.inherit": True}
SELECTORS = {
    "activeInputModes": "ActiveKeyboards", "systemUptime": "SystemBootTime",
    "volumeAvailableCapacity": "DiskSpace", "contentModificationDate": "FileTimestamp",
}


def selector_hits(path):
    # Objective-C messages need not have a corresponding undefined symbol.
    found = set()
    with path.open("rb") as stream:
        tail = b""
        while data := stream.read(1024 * 1024):
            window = tail + data
            found.update(key for key in SELECTORS if key.encode() + b"\0" in window)
            tail = window[-64:]
    return sorted(found)


def verify_permissions(role, main, values, team, identifier):
    if main and role != "EXECUTE":
        raise ValueError("主程序须为 EXECUTE")
    if main:
        expected = plist(ROOT / "D/D.entitlements")
        if values.get("com.apple.security.app-sandbox") is not True:
            raise ValueError("主程序缺少沙盒")
        optional = {"com.apple.developer.team-identifier": team,
                    "com.apple.application-identifier": f"{team}.{identifier}"}
        expected.update({k: v for k, v in optional.items() if k in values})
    else:
        expected = HELPER if role == "EXECUTE" else {}
    if any("get-task-allow" in k and v is not False for k, v in values.items()):
        raise ValueError("存在 get-task-allow 调试权限")
    values = {k: v for k, v in values.items() if not (
        k in {"get-task-allow", "com.apple.security.get-task-allow"} and v is False)}
    if values != expected or any(type(values[k]) is not type(v) for k, v in expected.items()):
        raise ValueError(f"{role} 权限不符 {sorted(values)}")


def signature(path, arch, main, identifier):
    run("codesign", "--verify", "--strict", "--arch", arch, path)
    details = run("codesign", "--display", "--arch", arch, "-vv", path).stderr.decode()
    team = re.search(r"^TeamIdentifier=([A-Z0-9]{10})$", details, re.M)
    if not team or not re.search(r"^Authority=(Apple Development:|Apple Distribution:|"
                                 r"3rd Party Mac Developer Application:)", details, re.M):
        raise ValueError("缺少有效团队或开发/分发签名")
    if main and f"Identifier={identifier}" not in details.splitlines():
        raise ValueError("签名标识与 Info.plist 不一致")
    header = run("otool", "-arch", arch, "-hv", path).stdout.decode()
    kinds = re.findall(r"\b(EXECUTE|DYLIB|BUNDLE)\b", header.splitlines()[-1] if header else "")
    if len(kinds) != 1:
        raise ValueError("无法识别 Mach-O 类型")
    raw = run("codesign", "--display", "--arch", arch, "--entitlements", "-", "--xml", path).stdout
    values = plistlib.loads(raw) if raw.strip() else {}
    verify_permissions(kinds[0], main, values, team[1], identifier)
    return dict(role=kinds[0], team=team[1], entitlements=values, development="Authority=Apple Development:" in details)


def imports(path, arch):
    lines = run("otool", "-arch", arch, "-L", path).stdout.decode().splitlines()
    if not lines or not lines[0].endswith(":"):
        raise ValueError("otool 依赖列表无效")
    libraries = [line.strip().split(" (compatibility")[0] for line in lines[1:] if line.strip()]
    symbols = set(run("nm", "-arch", arch, "-uj", path).stdout.decode().splitlines())
    if not symbols:
        raise ValueError("没有可核对的导入符号")
    return libraries, symbols


# Upstream iosMath bundle ships these two inert text resources with the
# execute bits set. Any path, mode or byte change requires a fresh review.
FONT_TEXT = {
    "GUST-FONT-LICENSE.txt": (1456, "2bd69affc3da00715116f713f57eab9707e96daf3562ad0215987b15b9c16f73"),
    "README-Latin-Modern-Math.txt": (4588, "e6fdd5fb44b656146fa988d191f58901c09a347d3f4fbaa3b45b24a6ad7ec30b"),
}
FONT_DIR = "Contents/Resources/iosMath_iosMath.bundle/Contents/Resources/fonts/"


def check_executable_resources(check, app, entries, native, core):
    # A mode bit alone does not make a Python resource an independent
    # codesign target. Check its signed bundle seal and engine declaration.
    manifests = {}
    resources = check.evidence["executableResources"] = {}
    for rel, entry in entries.items():
        if entry["kind"] != "file" or not entry["mode"] & 0o111 or rel in native:
            continue
        if (rel.startswith(FONT_DIR) and entry["mode"] == 0o755
                and FONT_TEXT.get(rel[len(FONT_DIR):]) == (entry["size"], entry["sha256"])):
            check.evidence.setdefault("iosMathNotices", []).append(rel)
            continue
        engine, _, name = rel.removeprefix(ENGINES).partition("/")
        if not rel.startswith(ENGINES) or engine not in core.ENGINE_CONTRACTS:
            check.errors.append(f"未识别的非 Mach-O 可执行文件 {rel}")
            continue
        if engine not in manifests:
            rows = read_json(app / ENGINES / engine / "engine.json")["files"]
            manifests[engine] = {row["path"]: row for row in rows}
            check.require(len(manifests[engine]) == len(rows), f"{engine} 文件声明重复")
        declared = manifests[engine].get(name, {})
        resources[rel] = entry["sha256"]
        check.require(declared.get("sha256") == entry["sha256"] and declared.get("executable") is True
                      and declared.get("sizeBytes") == entry["size"], f"可执行资源未匹配引擎清单 {rel}")
    check.notes.append(f"{len(resources)} 项带执行位的非原生资源按整包签名和引擎清单核对。")


def scan_native(sign, archs, api, privacy, app, info, native, core, config):
    try:
        primary = main_path(info)
    except ValueError as error:
        sign.errors.append(str(error))
        primary = None
    sign.require(primary in native, "缺少主程序")
    archs.require(primary in native, "缺少主程序架构")
    api.require(primary in native, "缺少主程序导入")
    privacy.require(primary in native, "缺少主程序调用证据")
    sign.notes.append("逐片验证开发或分发签名、同团队与角色权限。分发资格另验。")
    try:
        run("codesign", "--verify", "--deep", "--strict", app)
        sign.evidence["deepStrict"] = True
    except ValueError as error:
        sign.errors.append(str(error))
    api.notes.append("按 D-CLOSE-03 §7 扫描 otool -L 与 nm -uj，动态查找和苹果验证规则另验。")
    api.evidence["reviewed"] = PUBLIC
    hits = privacy.evidence["imports"] = {}
    selectors = privacy.evidence["selectors"] = {}
    teams = set()
    thin = core.ReleaseArchitectures()
    for rel, head in native.items():
        path = app / rel
        for key in selector_hits(path):
            selectors.setdefault(SELECTORS[key], {}).setdefault(rel, []).append(key)
        try:
            thin(Path(rel), head)
        except core.ResourceError as error:
            archs.errors.append(str(error))
        try:
            slices = run("lipo", "-archs", path).stdout.decode().split()
            if not slices:
                raise ValueError("没有可核对的架构")
        except ValueError as error:
            for check in (archs, sign, api):
                check.errors.append(f"{rel} {error}")
            continue
        archs.evidence[rel] = slices
        archs.require(slices == ["arm64"], f"{rel} {slices}")
        for arch in slices:
            key = f"{rel} [{arch}]"
            try:
                record = signature(path, arch, primary == rel, info.get("CFBundleIdentifier"))
                teams.add(record["team"])
                sign.evidence[key] = record
            except (ValueError, plistlib.InvalidFileException, ExpatError) as error:
                sign.errors.append(f"{key} {error}")
            try:
                libs, symbols = imports(path, arch)
            except ValueError as error:
                api.errors.append(f"{key} {error}")
                continue
            suspects = sorted(x for x in symbols if PRIVATE.match(x) and x not in PUBLIC)
            private = [lib for lib in libs if "PrivateFrameworks" in lib]
            api.evidence[key] = dict(imports=len(symbols), reviewed=sorted(symbols & PUBLIC.keys()),
                                     privateFrameworks=private, suspects=suspects)
            api.require(not suspects and not private, f"{key} {(suspects + private)[:6]}")
            for category, (pattern, _) in REASONS.items():
                matches = sorted(x for x in symbols if re.search(pattern, x, re.I))
                if matches:
                    hits.setdefault(category, {})[key] = matches
    for check in (sign, archs, api):
        check.require(native, "无 Mach-O")
        check.notes.append(f"发现 {len(native)} 个 Mach-O。")
    sign.require(len(teams) == 1, "签名团队不唯一或缺失")
    if text(config.get("D_RELEASE_TEAM")):
        sign.require(teams == {config["D_RELEASE_TEAM"]}, "签名团队与发行配置不符")
    if text(config.get("DEVELOPMENT_TEAM")):
        sign.require(teams == {config["DEVELOPMENT_TEAM"]}, "签名团队与配置不符")
    privacy.require(len(api.evidence) == 1 + sum(len(v) for v in archs.evidence.values())
                    and len(archs.evidence) == len(native) and hits, "缺少完整的导入扫描证据")


def preference_review(revision):
    # Never let a later checkout attest to the behavior of an older binary.
    if not re.fullmatch("[a-f0-9]{40}", revision):
        raise ValueError("产品版本无效")
    def at_revision(path):
        return subprocess.check_output(["git", "-C", str(ROOT), "show", revision + ":" + path],
                                       text=True, timeout=10, stderr=subprocess.DEVNULL)

    manifest = at_revision("Packages/UI/Package.swift")
    if not manifest.strip():
        raise ValueError("缺少界面模块声明")
    design = '.target(name: "DDesign"' in manifest
    ui = "Packages/UI/Sources/" + ("DDesign/" if design else "UI/")
    result = {}
    for name in ("Localization/UILanguageStore.swift", ("Views/" if design else "Views/Quick/") + "WorkbenchWindowTitlebar.swift"):
        source = at_revision(ui + name)
        if not source.strip():
            raise ValueError("缺少偏好调用源码")
        # A guard rejecting the global domain is not a read. Either
        # titlebar preference independently requires review.
        source = source.replace("appLanguageDomain != UserDefaults.globalDomain else { return }", "")
        markers = [key for key in (".globalDomain", "NSGlobalDomain",
                   "AppleActionOnDoubleClick", "AppleMiniaturizeOnDoubleClick") if key in source]
        if markers:
            result[name] = markers
    return result


def check_privacy(check, app, entries, receipt):
    main = RESOURCES + "PrivacyInfo.xcprivacy"
    required = {main, *(RESOURCES + bundle + ".bundle/Contents/Resources/PrivacyInfo.xcprivacy"
                        for bundle in ("ZIPFoundation_ZIPFoundation", "swift-crypto_Crypto"))}
    manifests = check.evidence["manifests"] = {}
    for rel, row in entries.items():
        if row["kind"] != "file" or not rel.endswith(".xcprivacy"):
            continue
        source = plist(app / rel)
        check.require(any(k.startswith("NSPrivacy") for k in source), f"{rel} 缺少隐私声明")
        declarations = manifests[rel] = {}
        for item in source.get("NSPrivacyAccessedAPITypes", []):
            category = item["NSPrivacyAccessedAPIType"]
            reasons = item["NSPrivacyAccessedAPITypeReasons"]
            check.require(category not in declarations and isinstance(reasons, list) and reasons
                          and all(map(text, reasons)), f"{rel} {category} 理由无效或重复")
            declarations[category] = reasons
    check.require(required <= manifests.keys(), f"缺少清单 {sorted(required - manifests.keys())}")
    for category, (_, expected) in REASONS.items():
        declared = manifests.get(main, {}).get("NSPrivacyAccessedAPICategory" + category, [])
        if expected or any(category in check.evidence.get(k, {}) for k in ("imports", "selectors")):
            check.require(declared and set(declared) == expected, f"{category} 未覆盖或理由变化，需复核")
    check.notes.append("按文件列出导入符号、选择器和清单理由。命中不能证明用途，逐 SDK 用途与动态调用待复核。")
    system = check.evidence["systemPreferences"] = {}
    try:
        archive = app.parents[2]
        report = read_json(archive.parent / "build/build-report.json")
        binary = "Contents/MacOS/" + plist(app / "Contents/Info.plist")["CFBundleExecutable"]
        if archive.suffix != ".xcarchive" or report["executableSHA256"] != entries[binary]["sha256"]:
            raise ValueError("签名主程序与构建回执不符")
        revision = report["production"]
        system.update(preference_review(revision))
        check.evidence["preferencesSource"] = revision
    except (OSError, ValueError, KeyError, TypeError, IndexError, subprocess.SubprocessError):
        system["source"] = ["未取得与此程序对应的偏好调用源码"]
    if system:
        check.evidence["systemPreferencesReview"] = receipt.get("systemPreferencesReview")
        check.require(confirmed(receipt.get("systemPreferencesReview")),
                      "系统语言及标题栏双击偏好对 CA92.1 的适用性需复核")


def reviewed_data():
    """sourceExample is one copy. Expand only the copies seen in CLOSE-03's inventory."""
    result = {}
    for row in read_json(SCRIPTS / "non-model-resource-data.json"):
        engine, relative = row["sourceExample"].split("/", 1)
        copies = {engine}
        if engine == "VideoEngine.dengine":
            if "/numpy/" in relative or "/lib2to3/" in relative:
                copies.update({"PitchEngine.dengine", "AudioEngine.dengine", "ExternalVideoEngine.dengine",
                               "MRT2MusicEngine.dengine", "ACEMusicEngine.dengine"})
            elif "/networkx/" in relative:
                copies.add("ACEMusicEngine.dengine")
        if engine == "MRT2MusicEngine.dengine" and "/sentencepiece/" in relative:
            copies.add("AudioEngine.dengine")
        for copy in copies:
            result[ENGINES + copy + "/" + relative] = row["sha256"]
    return result


def check_payload(check, app, entries, tests, core):
    check.evidence["testArtifacts"] = tests
    check.require(not tests, f"发现 {len(tests)} 处测试代码、商品或测试标记，详见 JSON")
    for label, function in (("media", core.check_media_payload), ("zeroWeights", core.check_zero_weights)):
        try:
            result = function(app)
            check.evidence[label] = True if result is None else result
        except core.ResourceError as error:
            check.errors.append(f"{label} {error}")
    reviewed = reviewed_data()
    digests = set(reviewed.values())
    observed = check.evidence["reviewedData"] = {}
    check.require(entries.get("Contents/Info.plist", {}).get("kind") == "file", "缺少受检应用信息")
    for path, row in entries.items():
        digest = row.get("sha256")
        if digest in digests or path in reviewed:
            check.require(reviewed.get(path) == digest and row["kind"] == "file",
                          f"已审数据的路径或摘要不符 {path}")
            observed[path] = digest
        if path.lower().endswith((".mlxfn", ".ort", ".torchscript")):
            check.errors.append(f"模型文件 {path}")
    for row in check.evidence.get("zeroWeights", {}).get("classifiedData", []):
        # Nested entries only inherit approval from an exact known outer archive.
        path = row["path"].split("!", 1)[0]
        check.require(path in observed, f"无审核记录 {row['path']}")
    check.notes.append(f"按完整路径和 SHA-256 核对了 {len(observed)} 项数据，不豁免测试源码。")


# Pinned DWorkbench catalog. Any change (including remote path or source)
# needs a fresh review, even if its accompanying checksum was also changed.
CATALOG_SHA = "820b3a755c165abf68e2e2700fd2df48ca85a1f5eaad6542cac861850f687257"
WAN = "wan21-t2v-1.3b-bf16"
ACE = "ace-step-1.5-xl-sft-f32-no-lm"
MRT = "mrt2-small-export-v1"
SPECIAL = {
    (WAN, "models_t5_umt5-xxl-enc-bf16.pth"): "7cace0da2b446bbbbc57d031ab6cf163a3d59b366da94e5afe36745b746fd81d",
    (WAN, "Wan2.1_VAE.pth"): "38071ab59bd94681c686fa51d75a1968f64e470262043be31f7a094e442fd981",
    (ACE, "checkpoints/acestep-v15-xl-sft/silence_latent.pt"):
        "a778e9dd942f5e8b2c09c55370782d318834432b03dabbcdf70e6ed49ad6358b",
    (MRT, "models/mrt2_small/mrt2_small.mlxfn"):
        "1a70b0de30b3e6ad054fe6a61a7765408f01127628e6362c1abc328809a3c422",
}
DATA = {".jinja", ".json", ".md", ".model", ".npz", ".onnx", ".safetensors", ".tflite", ".txt"}
READERS = {
    WAN: "VideoEngine.dengine/provider/d_video_prepare.py",
    ACE: "ACEMusicEngine.dengine/provider/d_ace_ssd.py",
    MRT: "MRT2MusicEngine.dengine/provider/d_mrt2_export.py",
}


def check_files(check, catalog):
    seen = set()
    special = check.evidence["specialFiles"] = []
    for model in catalog["entries"]:
        check.require(model["files"], f"{model['id']} 没有文件")
        for row in model["files"]:
            name = row["path"]
            key = (model["id"], name)
            check.require(key not in seen, f"重复清单项 {key}")
            seen.add(key)
            for path in (name, row.get("remotePath", name)):
                check.require(not set(path.split("/")) & {"", ".", ".."} and "\\" not in path,
                              f"无效路径 {path}")
                if key in SPECIAL:
                    check.require(row["sha256"] == SPECIAL[key] and Path(path).name == Path(name).name
                                  and row.get("digestAlgorithm", "sha256") == "sha256",
                                  f"特殊格式身份不符 {path}")
                else:
                    check.require(Path(path).name == "LICENSE" or Path(path).suffix in DATA,
                                  f"疑似可执行文件或未审格式 {path}")
            if key in SPECIAL:
                special.append(dict(model=model["id"], path=name, sha256=row["sha256"]))
    check.require(SPECIAL.keys() <= seen, "两项 Wan、ACE 或 MRT2 的固定文件缺失")
    check.evidence.update(models=len(catalog["entries"]), files=len(seen))


def reader_lines(source, model):
    """Parse, but do not import or evaluate, packaged Python source."""
    calls = []
    target = "mx.import_function" if model == MRT else "torch.load"
    for node in ast.walk(ast.parse(source)):
        if not isinstance(node, ast.Call) or ast.unparse(node.func) != target:
            continue
        if model == MRT:
            if not node.args or ast.unparse(node.args[0]) != "str(self._paths['graph'])":
                raise ValueError("未确认 MRT2 计算图输入")
        else:
            args = {kw.arg: kw.value for kw in node.keywords}
            if model == WAN and (not isinstance(args.get("map_location"), ast.Constant)
                                 or args["map_location"].value != "cpu"):
                raise ValueError("Wan 读取未限定 CPU")
            for key in (("weights_only", "mmap") if model == WAN else ("weights_only",)):
                if not isinstance(args.get(key), ast.Constant) or args[key].value is not True:
                    raise ValueError(f"{target} 第 {node.lineno} 行缺少 {key}=True")
            if len(node.args) != 1 or "pickle_module" in args or None in args:
                raise ValueError("存在未审反序列化参数")
            if model == ACE and "silence_latent" not in ast.unparse(node.args[0]):
                continue
        calls.append(node.lineno)
    return sorted(calls)


def check_downloads(check, app, entries):
    names = [path for path in entries if path.endswith("/release-model-catalog.json")]
    check.require(names == [CATALOG], f"下载清单位置或数量异常 {names}")
    digest = entries[CATALOG]["sha256"]
    check.evidence["catalogSHA256"] = digest
    check.require(digest == CATALOG_SHA == (app / CATALOG).with_suffix(".sha256").read_text().strip(),
                  "下载清单与已审版本或包内摘要不同")
    check_files(check, read_json(app / CATALOG))
    check.notes.extend([
        "核对 Wan 两个 .pth 在准备阶段用 torch.load(weights_only=True, mmap=True) 读取到 CPU。",
        "核对 ACE 的 silence_latent.pt 在 SSD 和常驻加载器用 torch.load(weights_only=True) 限制反序列化。",
        "MRT2 .mlxfn 是序列化 MLX 计算图，由随包 mx.import_function 还原算子和张量，"
        "会执行图计算，不作为 Python 源码或原生插件载入。仅核对固定版本和读取方式。",
    ])
    readers = check.evidence["readerLines"] = {}
    for model, reader in READERS.items():
        rel = ENGINES + reader
        check.require(entries[rel]["kind"] == "file", f"读取器不是普通文件 {rel}")
        readers[rel] = reader_lines((app / rel).read_bytes(), model)
        check.require(readers[rel], f"未确认读取方式 {rel}")
    resident = ENGINES + "ACEMusicEngine.dengine/vendor/acestep/core/generation/handler/"
    for rel in entries:
        if rel.startswith(resident) and rel.endswith(".py") and not TEST_FILE.search(rel):
            check.require(entries[rel]["kind"] == "file", f"读取器不是普通文件 {rel}")
            source = (app / rel).read_bytes()
            if b"silence_latent.pt" in source and b"torch.load" in source:
                readers[rel] = reader_lines(source, ACE)
    check.require(any(lines for path, lines in readers.items() if path.startswith(resident)),
                  "未确认随包 ACE 常驻加载器的受限读取")


def confirmed(record):
    return isinstance(record, dict) and record.get("passed") is True and text(record.get("ref"))


def check_contact(check, info, receipt):
    configured = check.evidence["configured"] = {}
    for key in CONTACT:
        value = info.get(key)
        configured[key] = text(value)
        if not text(value):
            check.notes.append(f"{key} 未配置，对应可选动作隐藏")
        elif key == "DSupportEmail":
            check.require(re.fullmatch(r"[^@\s?&#<>]+@[\w.-]+\.[A-Za-z]{2,}", value), f"{key} 格式无效")
        else:
            url = urlsplit(value)
            check.require(url.scheme == "https" and url.hostname and url.username is None
                          and url.port != 0 and not re.search(r"[\s{}<>\\]", value), f"{key} 格式无效")
    check.require(configured.get("DSupportURL") or configured.get("DSupportEmail"), "缺少支持网址或反馈邮箱")
    fields = ("privacyOffline", "aboutSupport", "helpSupport")
    if configured.get("DPrivacyURL"):
        fields += ("privacyURL",)
    evidence = check.evidence["C5"] = {name: receipt.get(name) for name in fields}
    for name, record in evidence.items():
        check.require(confirmed(record), f"缺少通过的 C5 实测记录 {name}")
    check.notes.append("仅核对配置与 Lead 对同一清单的实测记录。脚本不启动应用、不打开网址、不发送邮件。")


def compare(check, current, before, receipt):
    check.evidence["run"] = receipt.get("run")
    check.notes.append("比较包内完整路径、类型、模式、修改时间、链接目标和文件 SHA-256，仅覆盖留存变化。")
    if before is None:
        check.errors.append("已留 inventory.json，尚无运行后对照")
        return
    old = read_json(before)
    check.require(old.get("schemaVersion") == 1 and old.get("application") == current["application"],
                  "基线格式或应用名称不同")
    prior = old["entries"]
    latest = current["entries"]
    changes = dict(added=sorted(latest.keys() - prior.keys()), removed=sorted(prior.keys() - latest.keys()),
                   modified=sorted(k for k in prior.keys() & latest.keys() if prior[k] != latest[k]))
    check.evidence.update(changes)
    for kind, paths in changes.items():
        check.require(not paths, f"{kind} {len(paths)} 项 {paths[:3]}")
    check.require(confirmed(receipt.get("run")), "缺少该包运行记录，仅两份清单不能证明运行过")


def configuration(path):
    if path is None:
        return {}
    if path.is_symlink() or not path.is_file():
        raise ValueError("配置文件无效")
    # Only compare literal settings. C3 owns Xcode evaluation and identity validation.
    settings = {}
    for line in path.read_text().splitlines():
        match = re.fullmatch(r"\s*(\w+)\s*=\s*(.*?)\s*", line)
        if match:
            value = re.split(r"\s+//", match[2], 1)[0].strip('"').replace("$()", "")
            settings[match[1]] = value
    return settings


def markdown(report):
    def cell(value):
        return " ".join(value.split()).replace("|", r"\|").replace("<", "&lt;")

    lines = ["# 商店归档预检", "", f"应用 {cell(report['application'])}",
             "", f"清单 SHA-256 `{report['inventorySHA256']}`", "",
             "| 编号 | 检查 | 结论 | 证据与缺口 |", "|---|---|---|---|"]
    for row in report["checks"]:
        parts = row["errors"][:4]
        if len(row["errors"]) > 4:
            parts.append(f"另有 {len(row['errors']) - 4} 项，详见 checks.json")
        parts.extend(row["notes"])
        detail = "<br>".join(map(cell, parts)) or f"详见 checks.json 第 {row['id']} 项"
        lines.append(f"| {row['id']} | {row['title']} | {row['status']} | {detail} |")
    lines.extend(["", "## 需要账号", ""])
    lines.extend("- " + item for item in report["accountRequired"])
    return "\n".join(lines) + "\n"


def inspect(app, snapshot, native, tests, unsafe, options, digest):
    checks = {i: Check(i) for i in range(1, 11)}
    entries = snapshot["entries"]
    config = configuration(options.config)
    receipt = {}
    path = options.output / "evidence.json"
    if os.path.lexists(path):
        provided = read_json(path)
        if provided.get("inventorySHA256") == digest:
            receipt = provided
        else:
            for i in (7, 9, 10):
                checks[i].errors.append("evidence.json 未绑定本次清单摘要")
    if unsafe:
        for check in checks.values():
            check.evidence["unsafe"] = unsafe
            check.errors.append(f"外链、断链或特殊文件，停止读取包内资源 {unsafe[:3]}")
        return checks
    core = gate("prepare-development-resources")
    info = {}

    def attempt(numbers, fn, *args):
        try:
            fn(*args)
        except ToolError as error:
            for number in numbers:
                checks[number].tool_error = True
                checks[number].errors.append(str(error))
        except (ValueError, KeyError, TypeError, AttributeError, SyntaxError, OSError,
                plistlib.InvalidFileException, ExpatError, core.ResourceError) as error:
            for number in numbers:
                checks[number].errors.append(f"{type(error).__name__} {error}")

    attempt([6], lambda: info.update(plist(app / "Contents/Info.plist")))
    attempt([1], check_executable_resources, checks[1], app, entries, native, core)
    attempt([1, 2, 3, 7], scan_native, checks[1], checks[2], checks[3], checks[7],
            app, info, native, core, config)
    attempt([4], check_payload, checks[4], app, entries, tests, core)
    attempt([5], check_downloads, checks[5], app, entries)
    attempt([6], check_info, checks[6], app, info, config, native)
    attempt([7], check_privacy, checks[7], app, entries, receipt)
    attempt([8], check_icons, checks[8], app, info)
    attempt([9], check_contact, checks[9], info, receipt)
    attempt([10], compare, checks[10], snapshot, options.before, receipt)
    return checks


def execute(options):
    archive = options.archive
    app = application(archive).resolve(strict=True)
    output = options.output
    resolved = output.resolve()
    if (output.is_symlink() or resolved.is_relative_to(archive.resolve())
            or any(p.exists() and p.samefile(archive) for p in (resolved, *resolved.parents))):
        raise ValueError("输出须在归档之外且不能是链接")
    if options.before is not None and (options.before.is_symlink() or not options.before.is_file()):
        raise ValueError("--before 需要已存在的普通清单")
    # Do not let mkdir(parents=True) create transient directories under P
    # through a path such as P/nonexistent/../../after.
    options.output = output = resolved
    output.mkdir(parents=True, exist_ok=True)
    for name in ("inventory.json", "checks.json", "checks.md"):
        if os.path.lexists(output / name):
            raise ValueError(f"保留既有 {name}，请另选输出目录")
    snapshot, native, tests, unsafe = inventory(app)
    data = encoded(snapshot)
    digest = hashlib.sha256(data).hexdigest()
    write_new(output / "inventory.json", data)
    checks = inspect(app, snapshot, native, tests, unsafe, options, digest)
    rows = [check.result() for check in checks.values()]
    code = 0 if all(r["status"] == "通过" for r in rows) else 1
    if any(check.tool_error for check in checks.values()):
        code = 2
    report = dict(schemaVersion=1, application=app.name, inventorySHA256=digest,
                  checks=rows, accountRequired=ACCOUNT, passed=code == 0, exitCode=code)
    write_new(output / "checks.json", encoded(report))
    write_new(output / "checks.md", markdown(report).encode())
    return code


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--archive", required=True, type=Path)
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--before", type=Path)
    parser.add_argument("--config", type=Path)
    options = parser.parse_args(argv)
    previous = sys.dont_write_bytecode
    try:
        sys.dont_write_bytecode = True
        return execute(options)
    except Exception as error:
        print(f"C4 {type(error).__name__} {error}", file=sys.stderr)
        return 2
    finally:
        sys.dont_write_bytecode = previous


if __name__ == "__main__":
    sys.exit(main())
