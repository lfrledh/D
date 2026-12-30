"""Synthetic C4 fixtures. No signing, launch, network, account or model needed."""
import hashlib
import importlib.util
from pathlib import Path
import plistlib
import subprocess
import tempfile
import unittest
from unittest import mock


ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location("check_store", ROOT / "scripts/release/check_store.py")
store = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(store)
TEAM = "0123456789"
MACH_HEADER = bytes.fromhex("cffaedfe 0c000001 00000000 02000000") + bytes(16)
RECEIPT = {"passed": True, "ref": "synthetic/observation-1"}
SOURCE = ROOT / "Packages/UI/Sources/DWorkbench/Models/Resources/release-model-catalog.json"


def tools(name, *args):
    """Only the system tool boundary is simulated. Never execute a fixture."""
    stdout = stderr = b""
    if name == "codesign":
        if "--entitlements" in args:
            stdout = (ROOT / "D/D.entitlements").read_bytes()
        elif "--display" in args:
            stderr = f"Identifier=org.example.preview\nTeamIdentifier={TEAM}\nAuthority=Apple Development: Example\n".encode()
    elif name == "otool":
        stdout = b"MH_MAGIC_64 ARM64 EXECUTE\n" if "-hv" in args else b"Example:\n\t/usr/lib/libSystem.B.dylib\n"
    elif name == "nm":
        stdout = b"_CGSizeZero\n_NSUserDefaults\n_stat\n_mach_absolute_time\n_statfs\n"
    elif name == "lipo":
        stdout = b"arm64\n"
    else:
        raise AssertionError(name)
    return subprocess.CompletedProcess(args, 0, stdout, stderr)


class DocumentIdentityTests(unittest.TestCase):
    def test_rejects_stale_overridden_or_ambiguous_document_identifiers(self):
        doc = store.gate("project-document-settings")
        with tempfile.TemporaryDirectory() as folder:
            config = Path(folder) / "Identity.xcconfig"
            rows = [f"{k} = {v}" for k, v in store.document_settings().items()]
            for lines in (rows[:1], rows + rows[:1], rows + ["D_DPROJECT_TYPE[sdk=*] = other.app"],
                          [rows[0] + "2", rows[1]], [rows[0], rows[1] + ".other"]):
                config.write_text("\n".join(lines))
                with self.assertRaises(ValueError):
                    doc.checked(config=config)
            with self.assertRaises(ValueError):
                doc.projection(doc.SOURCE.read_text() * 2)


class StoreTests(unittest.TestCase):
    def test_exact_symbols_and_text_permissions(self):
        self.assertIn("_OBJC_CLASS_$_AVAsset", store.PUBLIC)
        other = "_OBJC_CLASS_$_AVAssetPrivateTest"
        self.assertTrue(store.PRIVATE.match(other))
        self.assertNotIn(other, store.PUBLIC)
        name = "GUST-FONT-LICENSE.txt"
        size, digest = store.FONT_TEXT[name]
        path = store.FONT_DIR + name
        row = dict(kind="file", mode=0o755, size=size, sha256=digest)
        for key, change, count in ((path, {}, 0), ("Other/" + name, {}, 1),
                                   (path, {"mode": 0o777}, 1), (path, {"sha256": "f"*64}, 1)):
            check = store.Check(1)
            store.check_executable_resources(check, None, {key: {**row, **change}}, {}, None)
            self.assertEqual(len(check.errors), count)


    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name).resolve()
        self.archive = self.root / "Fixture.xcarchive"
        self.app = self.archive / "Products/Applications/Another Name.app"
        self.app.mkdir(parents=True)
        self.output = self.root / "first"
        source = (ROOT / "D/Info.plist").read_text()
        settings = store.configuration(ROOT / "Release/Identity.xcconfig")
        for key in ("D_DPROJECT_TYPE", "D_DPROJECT_EXTENSION", "D_PROJECT_ICON_FILE",
                    "D_SUPPORT_EMAIL", "D_SUPPORT_URL", "D_PRIVACY_URL"):
            source = source.replace(f"$({key})", settings[key])
        self.info = plistlib.loads(source.encode())
        self.info.update(CFBundleExecutable="Runner", CFBundleName="Another Name",
                         CFBundleDisplayName="Another", CFBundlePackageType="APPL",
                         CFBundleVersion="2026.1225.1429", CFBundleShortVersionString="1.0",
                         CFBundleIdentifier="org.example.preview", LSMinimumSystemVersion="26.2",
                         ITSAppUsesNonExemptEncryption=False, NSHumanReadableCopyright="Example",
                         SKIncludeConsumableInAppPurchaseHistory=True, UnknownFixture={"retained": True})
        store.project(self.info)["LSHandlerRank"] = "Owner"

    def put(self, rel, data):
        path = self.app / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(data)
        return path

    def bundle(self):
        self.put("Contents/Info.plist", plistlib.dumps(self.info))
        self.put("Contents/MacOS/Runner", MACH_HEADER).chmod(0o755)
        localized = dict.fromkeys(store.USAGE | {store.project(self.info)["CFBundleTypeName"]}, "Description")
        for locale in ("en", "zh-Hans"):
            self.put(store.RESOURCES + locale + ".lproj/InfoPlist.strings", plistlib.dumps(localized))

    def invoke(self, *extra, output=None):
        with mock.patch.object(store, "run", side_effect=tools):
            return store.main(["--archive", str(self.archive), "--output", str(output or self.output), *map(str, extra)])

    def test_report_initial_failures_and_no_overwrite(self):
        self.bundle()
        self.assertEqual(self.invoke(), 1)
        inventory = (self.output / "inventory.json").read_bytes()
        report = store.read_json(self.output / "checks.json")
        self.assertEqual(report["inventorySHA256"], hashlib.sha256(inventory).hexdigest())
        self.assertEqual(report["application"], "Another Name.app")
        self.assertEqual(len(report["checks"]), 10)
        self.assertTrue(report["accountRequired"])
        rows = {r["id"]: r for r in report["checks"]}
        for i in (1, 2, 3, 4, 6):
            self.assertEqual(rows[i]["status"], "通过", rows[i])
        for i in (5, 7, 8, 9, 10):
            self.assertEqual(rows[i]["status"], "不通过", rows[i])
        self.assertIn("需要账号", (self.output / "checks.md").read_text())
        self.assertEqual(self.invoke(), 2)
        self.assertEqual((self.output / "inventory.json").read_bytes(), inventory)
        self.assertTrue(store.plist(self.app / "Contents/Info.plist")["UnknownFixture"]["retained"])

    def test_contact_supports_mail_fallback_and_offline_policy(self):
        receipt = dict.fromkeys(("privacyOffline", "aboutSupport", "helpSupport"), RECEIPT)
        for contact in ({"DSupportEmail": "help@example.org"}, {"DSupportURL": "https://example.org/"}):
            check = store.Check(9)
            store.check_contact(check, contact, receipt)
            self.assertFalse(check.errors, check.errors)
            store.check_contact(check, {**contact, "DPrivacyURL": "https://example.org/privacy"}, receipt)
            self.assertIn("缺少通过的 C5 实测记录 privacyURL", check.errors)
        check = store.Check(9)
        store.check_contact(check, {}, receipt)
        self.assertTrue(check.errors)

    def test_full_synthetic_comparison_and_receipt_binding(self):
        self.info.update(DSupportEmail="contact@example.org", DSupportURL="https://example.org/help",
                         DPrivacyURL="https://example.org/privacy", CFBundleIconFile="Main")
        store.project(self.info)["CFBundleTypeIconFile"] = "Project.icns"
        self.bundle()
        for name in ("Main", "Project"):
            self.put(store.RESOURCES + name + ".icns", b"icns\0\0\0\x11ic08\0\0\0\x09x")
        for prefix in ("", "ZIPFoundation_ZIPFoundation.bundle/Contents/Resources/",
                       "swift-crypto_Crypto.bundle/Contents/Resources/"):
            self.put(store.RESOURCES + prefix + "PrivacyInfo.xcprivacy", (ROOT / "D/PrivacyInfo.xcprivacy").read_bytes())
        self.put(store.CATALOG, SOURCE.read_bytes())
        self.put(str(Path(store.CATALOG).with_suffix(".sha256")), SOURCE.with_suffix(".sha256").read_bytes())
        for model, reader in store.READERS.items():
            backend = {store.WAN: "mlx.video.wan21", store.ACE: "mlx.audio.ace15xl", store.MRT: "mlx.audio.mrt2"}[model]
            self.put(store.ENGINES + reader, (ROOT / "Engines" / backend / "Python" / Path(reader).name).read_bytes())
        self.put(store.ENGINES + "ACEMusicEngine.dengine/vendor/acestep/core/generation/handler/loader.py",
                 b"torch.load(checkpoint / 'silence_latent.pt', weights_only=True)")
        self.assertEqual(self.invoke(), 1)
        before = self.output / "inventory.json"
        receipt = dict.fromkeys(("run", "systemPreferencesReview", "privacyOffline", "privacyURL",
                                 "aboutSupport", "helpSupport"), RECEIPT)
        receipt["inventorySHA256"] = hashlib.sha256(before.read_bytes()).hexdigest()
        after = self.root / "after"
        after.mkdir()
        (after / "evidence.json").write_bytes(store.encoded(receipt))
        config = self.root / "Identity.xcconfig"
        config.write_text("PRODUCT_BUNDLE_IDENTIFIER = org.example.preview\nD_SUPPORT_URL = https:/$()/example.org/help\n")
        code = self.invoke("--before", before, "--config", config, output=after)
        rows = store.read_json(after / "checks.json")["checks"]
        self.assertEqual(code, 0, [r["errors"] for r in rows])
        changed = self.root / "changed"
        changed.mkdir()
        (changed / "evidence.json").write_bytes(store.encoded(receipt))
        self.put("Contents/unexpected", b"x")
        self.assertEqual(self.invoke("--before", before, output=changed), 1)
        rows = store.read_json(changed / "checks.json")["checks"]
        self.assertEqual(rows[9]["evidence"]["added"], ["Contents/unexpected"])
        self.assertEqual(rows[8]["status"], "不通过")

    def test_baseline_records_link_modes_and_removed_files(self):
        item = self.put("p/q/asset", b"abcd")
        link = self.app / "alias"
        link.symlink_to("p/q/asset")
        first, _, _, unsafe = store.inventory(self.app)
        self.assertFalse(unsafe)
        self.assertEqual(first["entries"]["alias"]["target"], "p/q/asset")
        path = self.root / "old.json"
        path.write_bytes(store.encoded(first))
        check = store.Check(10)
        store.compare(check, first, path, {})
        self.assertTrue(check.errors)
        item.chmod(0o600)
        item.write_bytes(b"abce")
        link.unlink()
        check = store.Check(10)
        store.compare(check, store.inventory(self.app)[0], path, {"run": RECEIPT})
        self.assertIn("p/q/asset", check.evidence["modified"])
        self.assertIn("alias", check.evidence["removed"])

    def test_preference_review_uses_fixed_source_and_rejects_missing_files(self):
        revision = "a" * 40
        with mock.patch.object(store.subprocess, "check_output", side_effect=[
                '.target(name: "UI", dependencies: [])',
                "settings.persistentDomain(forName: UserDefaults.globalDomain)",
                'defaults.bool(forKey: "AppleMiniaturizeOnDoubleClick")']) as read:
            self.assertEqual(len(store.preference_review(revision)), 2)
            for call in read.call_args_list:
                self.assertTrue(call.args[0][-1].startswith(revision + ":"))
            self.assertIn("UI/Views/Quick/", read.call_args_list[-1].args[0][-1])
        with mock.patch.object(store.subprocess, "check_output", side_effect=[
                '.target(name: "DDesign", dependencies: [])', "import Foundation", "NSGlobalDomain"]) as read:
            self.assertEqual(len(store.preference_review(revision)), 1)
            self.assertIn("DDesign/Views/", read.call_args_list[-1].args[0][-1])
        for inputs in [[""], ['.target(name: "DDesign")', ""], ['.target(name: "UI")', "import Foundation", ""]]:
            with mock.patch.object(store.subprocess, "check_output", side_effect=inputs):
                with self.assertRaises(ValueError):
                    store.preference_review(revision)

    def test_output_protection_and_external_link(self):
        self.assertEqual(self.invoke(output=self.app / "inside"), 2)
        self.assertFalse((self.app / "inside").exists())
        self.assertEqual(self.invoke("--before", self.output / "inventory.json"), 2)
        (self.app / "link").symlink_to(self.root)
        self.assertEqual(self.invoke(), 1)
        rows = store.read_json(self.output / "checks.json")["checks"]
        self.assertTrue(all("link" in r["evidence"]["unsafe"] for r in rows))

    def test_signature_entitlements_and_import_boundaries(self):
        self.put("Contents/MacOS/Runner", b"activeInputModes\0")
        store.verify_permissions("EXECUTE", True,
                                 {**store.plist(ROOT / "D/D.entitlements"), "com.apple.security.get-task-allow": False},
                                 TEAM, "org.example.preview")
        for role, main, permissions in (
            ("EXECUTE", True, {**store.plist(ROOT / "D/D.entitlements"), "get-task-allow": 0}),
            ("EXECUTE", True, {**store.plist(ROOT / "D/D.entitlements"), "com.apple.security.get-task-allow": True}),
            ("EXECUTE", False, {"com.apple.security.app-sandbox": True}),
            ("EXECUTE", False, {**store.HELPER, "com.apple.security.network.client": True}),
            ("BUNDLE", False, store.HELPER),
        ):
            with self.assertRaises(ValueError):
                store.verify_permissions(role, main, permissions, TEAM, "org.example.preview")
        store.verify_permissions("EXECUTE", False, store.HELPER, TEAM, "org.example.preview")
        checks = [store.Check(n) for n in (1, 2, 3, 7)]
        # Keep this synthetic binary free of required-reason imports. The
        # SDK review list itself now includes NSUserDefaults.
        bad = (["/System/Library/PrivateFrameworks/Example"],
               {"_CGSizeZero", "_OBJC_CLASS_$_AVAsset", "_CGSizeZeroExtra"})
        with mock.patch.object(store, "run", side_effect=tools), mock.patch.object(store, "imports", return_value=bad):
            store.scan_native(*checks, self.app, self.info, {"Contents/MacOS/Runner": b"\xca\xfe\xba\xbe"},
                              store.gate("prepare-development-resources"), {"DEVELOPMENT_TEAM": "OTHER"})
        for check in checks:
            self.assertTrue(check.errors)
        self.assertIn("ActiveKeyboards", checks[3].evidence["selectors"])
        hit = checks[2].evidence["Contents/MacOS/Runner [arm64]"]
        self.assertEqual(hit["suspects"], ["_CGSizeZeroExtra"])
        self.assertTrue(hit["privateFrameworks"])

    def test_reviewed_data_requires_path_and_digest(self):
        core = mock.Mock()
        core.check_zero_weights.return_value = {"classifiedData": []}
        allowed = store.reviewed_data()
        path = store.ENGINES + "ACEMusicEngine.dengine/python/lib/python3.12/site-packages/distutils-precedence.pth"
        for name, digest, good in ((path, allowed[path], True), (path + ".copy", allowed[path], False),
                                   (path, "0" * 64, False)):
            check = store.Check(4)
            entries = {name: {"sha256": digest, "kind": "file"}, "Contents/Info.plist": {"kind": "file"}}
            store.check_payload(check, self.app, entries, {}, core)
            self.assertEqual(not check.errors, good)

    def test_executable_resources_are_not_ignored(self):
        path = store.ENGINES + "AudioEngine.dengine/"
        self.put(path + "resource.py", b"abc").chmod(0o755)
        declaration = {"path": "resource.py", "sha256": hashlib.sha256(b"abc").hexdigest(),
                       "executable": True, "sizeBytes": 3}
        self.put(path + "engine.json", store.encoded({"files": [declaration]}))
        core = store.gate("prepare-development-resources")
        for expected in (True, False):
            row = store.Check(1)
            store.check_executable_resources(row, self.app, store.inventory(self.app)[0]["entries"], {}, core)
            self.assertEqual(not row.errors, expected)
            self.put(path + "resource.py", b"xyz")

    def test_statistical_methods_require_exact_path_digest_and_no_test_marker(self):
        from unittest.mock import patch
        for rel in store.STATISTICAL_METHODS:
            self.put(rel, b"bad bytes")
            self.assertIn(rel, store.inventory(self.app)[2])
            sample = b"def legitimate_function(): pass"
            other = rel.replace("/scipy/stats/", "/wrong/")
            self.put(other, sample)
            self.put(rel, sample)
            with patch.dict(store.STATISTICAL_METHODS, {rel: hashlib.sha256(sample).hexdigest()}):
                hits = store.inventory(self.app)[2]
                self.assertIn(other, hits)
                self.assertNotIn(rel, hits)
            sample = b"D_STOREKIT_LOCAL_TEST"
            self.put(rel, sample)
            with patch.dict(store.STATISTICAL_METHODS, {rel: hashlib.sha256(sample).hexdigest()}):
                self.assertIn(rel, store.inventory(self.app)[2])

    def test_real_payload_gates_and_marker_across_blocks(self):
        self.put("script.data", b" " * (1024 * 1024 - 4) + b"d.localtest.tip.tier1")
        self.put("local.dat.txt", "D_LOCAL_TEST_TIP_01".encode("utf-16-le"))
        self.put("embedded/ffmpeg", b"tool")
        self.put("weights.pth", b"uncertified")
        self.put("helper/tests/example.py", b"x = 1")
        self.put("Example.storekit", b"{}")
        snapshot, _, tests, _ = store.inventory(self.app)
        self.assertEqual(set(tests), {"script.data", "local.dat.txt", "helper/tests/example.py", "Example.storekit"})
        check = store.Check(4)
        store.check_payload(check, self.app, snapshot["entries"], tests, store.gate("prepare-development-resources"))
        self.assertTrue(any("media" in x for x in check.errors))
        self.assertTrue(any("zeroWeights" in x for x in check.errors))

    def test_download_catalog_and_readers_reject_drift(self):
        catalog = store.read_json(SOURCE)
        check = store.Check(5)
        store.check_files(check, catalog)
        self.assertFalse(check.errors)
        self.assertEqual(len(check.evidence["specialFiles"]), 4)
        catalog["entries"][0]["files"][0]["remotePath"] = "other.py"
        for model in catalog["entries"]:
            for item in model["files"]:
                if item["path"].endswith(".pt"):
                    item["sha256"] = "f" * 64
        store.check_files(check, catalog)
        self.assertTrue(any("other.py" in err for err in check.errors))
        self.assertTrue(any("silence_latent.pt" in err for err in check.errors))
        for unsafe in ("torch.load(p)", "torch.load(p, weights_only=False)", "torch.load(p, weights_only=flag)"):
            with self.assertRaises(ValueError):
                store.reader_lines(unsafe, store.ACE)
        self.assertFalse(store.reader_lines("# torch.load(p, weights_only=True)", store.ACE))

    def test_version_localization_and_preview(self):
        self.info.update(CFBundleVersion="2026.12.25-1429", DDeliveryChannel="local-preview")
        self.bundle()
        self.put(store.RESOURCES + "en.lproj/InfoPlist.strings", plistlib.dumps({"other": "Only"}))
        check = store.Check(6)
        store.check_info(check, self.app, self.info, {}, {"Contents/MacOS/Runner"})
        for message in ("CFBundleVersion", "DDeliveryChannel", "InfoPlist.strings"):
            self.assertTrue(any(message in error for error in check.errors))

    def test_document_configuration_error_keeps_report_and_is_not_an_app_finding(self):
        self.bundle()
        real_gate = store.gate
        def load(name):
            if name == "project-document-settings":
                raise ValueError("inconsistent projection")
            return real_gate(name)

        with mock.patch.object(store, "gate", side_effect=load):
            code = store.main(["--archive", str(self.app), "--output", str(self.output)])
        self.assertEqual(code, 2)
        report = store.read_json(self.output / "checks.json")
        self.assertEqual(report["exitCode"], 2)
        self.assertIn("inconsistent projection", str(report))
        self.assertTrue((self.output / "inventory.json").is_file())

    def test_tool_failure_keeps_reports(self):
        self.bundle()
        with mock.patch.object(store, "run", side_effect=store.ToolError("unavailable")):
            code = store.main(["--archive", str(self.app), "--output", str(self.output)])
        self.assertEqual(code, 2)
        self.assertEqual(store.read_json(self.output / "checks.json")["exitCode"], 2)
        self.assertTrue((self.output / "inventory.json").is_file())


if __name__ == "__main__":
    unittest.main()
