import hashlib
import json
import plistlib
import stat
import tempfile
import unittest
import zipfile
from pathlib import Path
from unittest.mock import patch
from IPADistribution import BUNDLE, MIB, source, validate

class DistributionTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.ipa = Path(tmp.name) / "GarlicTransfer-iOS-0.4.23.ipa"
        self.info = {
            "CFBundleIdentifier": BUNDLE, "CFBundleExecutable": "GarlicTransferIOS",
            "CFBundleShortVersionString": "0.4.23", "GarlicBuildVersion": "0.4.23",
            "CFBundleVersion": "275", "GarlicBuildNumber": "275", "MinimumOSVersion": "17.0",
            "NSLocalNetworkUsageDescription": "Connect to your PS5.",
        }

    def write(self, extras=()):
        with zipfile.ZipFile(self.ipa, "w") as archive:
            archive.writestr("Payload/App.app/Info.plist", plistlib.dumps(self.info))
            archive.writestr("Payload/App.app/GarlicTransferIOS", b"test binary")
            for key, value in extras:
                archive.writestr(key, value)

    def validate(self):
        return validate(self.ipa, "0.4.23", "275")

    def test_source_matches_ipa(self):
        self.write()
        info, privacy = self.validate()
        repo = "jxz4y/GarlicTransfer-iOS"
        metadata = source(self.ipa, info, privacy, ["test.entitlement"], repo, "a"*40, "2026-12-05")
        app = metadata["apps"][0]
        entry = app["versions"][0]
        self.assertEqual(app["bundleIdentifier"], BUNDLE)
        self.assertEqual(metadata["iconURL"], f"https://raw.githubusercontent.com/{repo}/"+ "a"*40 + "/Branding/AngelGarlic.webp")
        self.assertEqual(app["iconURL"], metadata["iconURL"])
        self.assertEqual(entry["date"], "2026-12-05T00:00:00Z")
        self.assertEqual(app["versionDate"], entry["date"])
        self.assertEqual(app["minOSVersion"], entry["minOSVersion"])
        self.assertEqual(app["downloadURL"], entry["downloadURL"])
        self.assertEqual(app["size"], entry["size"])
        self.assertEqual(entry["version"], "0.4.23")
        self.assertEqual(entry["buildVersion"], "275")
        self.assertEqual(entry["minOSVersion"], "17.0")
        self.assertEqual(entry["size"], self.ipa.stat().st_size)
        self.assertEqual(entry["sha256"], hashlib.sha256(self.ipa.read_bytes()).hexdigest())
        self.assertEqual(entry["downloadURL"], "https://github.com/jxz4y/GarlicTransfer-iOS/releases/download/v0.4.23/GarlicTransfer-iOS-0.4.23.ipa")
        self.assertEqual(app["appPermissions"], {"entitlements": ["test.entitlement"], "privacy": {"NSLocalNetworkUsageDescription": "Connect to your PS5."}})
        from PublishingRehearsal import package_files
        source_file = self.ipa.with_name("sideload-source.json")
        source_file.write_text(json.dumps(metadata), encoding="utf-8")
        files = package_files(self.ipa, "0.4.23", "275", "42", repo, "stable", source_file)
        checksum, label = files[self.ipa.name + ".sha256"]
        self.assertEqual(checksum.decode(), f"{entry['sha256']}  {self.ipa.name}\n")
        self.assertEqual(label, "SHA-256 checksum (build 275, run 42)")
        self.assertEqual(files["sideload-source.json"], files["altstore-source.json"])
        with self.assertRaisesRegex(ValueError, "filename"):
            package_files(self.ipa.with_name("GarlicTransfer-iOS-0.4.23-b275.ipa"),
                          "0.4.23", "275", "42", repo, "stable", source_file)

    def test_build_specific_filename(self):
        self.ipa = self.ipa.with_name("GarlicTransfer-iOS-0.4.23-b275.ipa")
        self.write()
        info, privacy = self.validate()
        entry = source(self.ipa, info, privacy, [], "jxz4y/GarlicTransfer-iOS", "a"*40)["apps"][0]["versions"][0]
        self.assertTrue(entry["downloadURL"].endswith("/GarlicTransfer-iOS-0.4.23-b275.ipa"))
        bad = self.ipa.with_name("GarlicTransfer-iOS-0.4.23-b276.ipa")
        self.ipa.rename(bad)
        with self.assertRaisesRegex(ValueError, "filename"):
            validate(bad, "0.4.23", "275")

    def test_multiple_apps_rejected(self):
        self.write([("Payload/Other.app/Info.plist", b"extra")])
        with self.assertRaisesRegex(ValueError, "one top-level app"):
            self.validate()

    def test_symbolic_link_rejected(self):
        link = zipfile.ZipInfo("Payload/App.app/link")
        link.create_system = 3
        link.external_attr = (stat.S_IFLNK | 0o777) << 16
        self.write([(link, b"../outside")])
        with self.assertRaisesRegex(ValueError, "symbolic"):
            self.validate()

    def test_bad_paths_rejected(self):
        for name in ("Payload/App.app/../outside", "Payload/App.app/private.p12", "Payload/App.app/info.plist"):
            with self.subTest(name=name):
                self.write([(name, b"test")])
                with self.assertRaises(ValueError):
                    self.validate()

    def test_wrong_build_rejected(self):
        self.info["CFBundleVersion"] = "276"
        self.write()
        with self.assertRaisesRegex(ValueError, "build number"):
            self.validate()

    def test_wrong_bundle_rejected(self):
        self.info["CFBundleIdentifier"] = "other.app"
        self.write()
        with self.assertRaisesRegex(ValueError, "bundle identifier"):
            self.validate()

    def test_oversized_expansion_rejected_before_inflation(self):
        self.write([("Payload/App.app/large", b"data")])
        with zipfile.ZipFile(self.ipa) as archive:
            entries = archive.infolist()
        entries[-1].file_size = 200 * MIB
        with patch.object(zipfile.ZipFile, "infolist", return_value=entries), \
                patch.object(zipfile.ZipFile, "testzip") as check_crc:
            with self.assertRaisesRegex(ValueError, "IPA expansion"):
                self.validate()
            check_crc.assert_not_called()

    def test_diagnostic_catalog_matches_source_bytes(self):
        expected = self.ipa.with_name("DiagnosticCatalog.json")
        expected.write_bytes(b'{"schema":1}')
        catalog = "Payload/App.app/DiagnosticCatalog.json"
        for extras in ([], [(catalog, b'{"schema":2}')]):
            with self.subTest(extras=extras):
                self.write(extras)
                with self.assertRaisesRegex(ValueError, "diagnostic catalog"):
                    validate(self.ipa, "0.4.23", "275", diagnostic_catalog=expected)
        self.write([(catalog, expected.read_bytes())])
        validate(self.ipa, "0.4.23", "275", diagnostic_catalog=expected)

    def test_bad_repository_rejected(self):
        self.write()
        info, privacy = self.validate()
        with self.assertRaisesRegex(ValueError, "repository"):
            source(self.ipa, info, privacy, [], "https://evil.example", "a"*40)

if __name__ == "__main__":
    unittest.main()
