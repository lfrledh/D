import datetime as dt
import hashlib
import json
import importlib.util
import tempfile
import unittest
from pathlib import Path

spec = importlib.util.spec_from_file_location("archive", Path(__file__).parents[1] / "release/archive.py")
archive = importlib.util.module_from_spec(spec)
spec.loader.exec_module(archive)


class ExportTests(unittest.TestCase):
    def setUp(self):
        self.team = "A123456789"
        self.now = dt.datetime(2026, 12, 25)
        self.cfg = dict(signingTeam=self.team, bundleID="org.example.studio")
        self.cert = hashlib.sha1(b"fixture").hexdigest().upper()
        self.keys = {self.cert: "app", "B" * 40: "installer"}
        self.profile = dict(TeamIdentifier=[self.team], ApplicationIdentifierPrefix=["OLDPREFIX"],
                            Platform=["OSX"], ExpirationDate=self.now + dt.timedelta(days=1),
                            Entitlements={"com.apple.application-identifier": "OLDPREFIX.org.example.studio"},
                            DeveloperCertificates=[b"fixture"], UUID="profile-uuid")

    def test_project_file_name_may_contain_spaces(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "Identity.xcconfig"
            path.write_text('D_PRODUCT_FILE_NAME = "Studio One" // example\nD_SUPPORT_URL = https:/$()/example.org/')
            self.assertEqual(archive.identity(path),
                             dict(D_PRODUCT_FILE_NAME="Studio One", D_SUPPORT_URL="https://example.org/"))

    def test_manual_export_only(self):
        options, errors = archive.export_settings(self.cfg, self.profile, self.keys, self.now)
        self.assertFalse(errors)
        self.assertEqual(options["destination"], "export")
        self.assertEqual(options["provisioningProfiles"], {"org.example.studio": "profile-uuid"})
        self.assertFalse(options["manageAppVersionAndBuildNumber"])
        self.assertEqual(options["signingStyle"], "manual")
        self.assertEqual(archive.NEEDS_DISTRIBUTION, 78)

    def test_missing_credentials_reported_together(self):
        self.assertEqual(len(archive.export_settings(self.cfg, {}, {}, self.now)[1]), 3)

    def test_reject_wrong_or_expired_profile(self):
        for override in (dict(ProvisionedDevices=[]), dict(Platform=["iOS"]), dict(TeamIdentifier=["X"]),
                         dict(ExpirationDate=self.now), dict(DeveloperCertificates=[b"other"]),
                         dict(Entitlements={"application-identifier": "OLDPREFIX.*"}),
                         dict(Entitlements={**self.profile["Entitlements"], "com.apple.security.get-task-allow": True})):
            with self.subTest(override=override):
                self.assertIsNone(archive.export_settings(self.cfg, {**self.profile, **override},
                                                          self.keys, self.now)[0])

    def test_certificate_types_and_team(self):
        names = [f"Apple Distribution: Example ({self.team})", "Mac Installer Distribution: Example (OTHER)",
                 f"Apple Development: Example ({self.team})", f"3rd Party Mac Developer Installer: Example ({self.team})"]
        listing = "\n".join(f'{str(i)*40} "{name}"' for i, name in enumerate(names))
        self.assertEqual(archive.certificate_names(listing, self.team), {"0"*40:"app", "3"*40:"installer"})

    def test_exercise_never_uses_previous_bundle_or_production_identity(self):
        source = dict(preparedResources="/a", signingConfig="/b", sourcePackages="/c", packageCache="/d",
                      bundleID="first-test.D", signingTeam=self.team)
        settings = dict(D_PRODUCT_FILE_NAME="Rehearsal", D_RELEASE_TEAM="", D_RELEASE_BUNDLE_ID="")
        cfg = archive.configuration(source, settings, Path("/somewhere"), "a"*40, True)
        self.assertTrue(cfg["bundleID"].startswith("first-test.D.preview."))
        self.assertTrue(cfg["outputApp"].endswith("/Rehearsal.app"))
        self.assertEqual((cfg["configuration"], cfg["channel"]), ("Release", "store"))
        for flag in (False, True):
            with self.assertRaises(ValueError):
                archive.configuration(source, {**settings, "D_RELEASE_BUNDLE_ID":"first-test.D"},
                                      Path("/somewhere"), "a"*40, flag)

    def test_document_identifiers_expand_to_the_same_stable_swift_values(self):
        # This test reads the source and configuration even when LaunchServices
        # has not registered a development copy of the app on this Mac.
        settings = archive.identity(archive.IDENTITY)
        src = (archive.ROOT / "Packages/UI/Sources/DWorkbench/Project/ProjectModels.swift").read_text()
        for setting, constant in (("D_DPROJECT_TYPE", "typeIdentifier"), ("D_DPROJECT_EXTENSION", "filenameExtension")):
            self.assertIn(f'public static let {constant} = "{settings[setting]}"', src)
            self.assertIn(f"$({setting})", (archive.ROOT / "D/Info.plist").read_text())

    def test_audit_crash_or_incomplete_report_cannot_be_mistaken_for_missing_certificate(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp)
            (folder / "inventory.json").write_bytes(b"[]")
            (folder / "checks.md").write_text("fixtures")
            data = dict(schemaVersion=1, application="Example.app", inventorySHA256=hashlib.sha256(b"[]").hexdigest(),
                        checks=[dict(id=i, status="不通过") for i in range(1, 11)], passed=False, exitCode=1)
            p = folder / "checks.json"
            p.write_text(json.dumps(data))
            archive.validated_audit(folder, 1, "Example.app")
            for update in [dict(checks=data["checks"][:-1]), dict(exitCode=0), dict(inventorySHA256="other")]:
                p.write_text(json.dumps({**data, **update}))
                with self.assertRaises(ValueError):
                    archive.validated_audit(folder, 1, "Example.app")

    def test_output_does_not_reuse_an_existing_path(self):
        with tempfile.TemporaryDirectory() as temp:
            with self.assertRaises(ValueError):
                archive.reserve(Path(temp).resolve(), {}, Path("existing.json"))
