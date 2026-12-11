import plistlib
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch
from PackageSaveEditorPython import install, wrap_extension


class PythonFrameworkTests(unittest.TestCase):
    def test_nested_module_has_reciprocal_markers(self):
        with tempfile.TemporaryDirectory() as temp:
            app = Path(temp) / "App.app"
            base = app / "python" / "packages"
            extension = base / "example" / "_native.abi3.so"
            extension.parent.mkdir(parents=True)
            extension.write_bytes(b"test")
            checked = []
            framework = wrap_extension(app, base, extension, checked.append)
            self.assertEqual(checked, [extension])
            self.assertFalse(extension.exists())
            marker = extension.with_suffix(".fwork")
            binary = app / marker.read_text().strip()
            self.assertEqual(binary.read_bytes(), b"test")
            origin = framework / (binary.name + ".origin")
            self.assertEqual(app / origin.read_text().strip(), marker)
            info = plistlib.loads((framework / "Info.plist").read_bytes())
            self.assertEqual(info["CFBundleExecutable"], "example._native")
            self.assertEqual(info["CFBundleSupportedPlatforms"], ["iPhoneOS"])

    def test_duplicate_framework_is_rejected(self):
        with tempfile.TemporaryDirectory() as temp:
            app = Path(temp) / "App.app"
            base = app / "python"
            base.mkdir(parents=True)
            a = base / "_native.abi3.so"
            b = base / "_native.cpython-313-ios.so"
            a.write_bytes(b"a")
            b.write_bytes(b"b")
            wrap_extension(app, base, a, lambda _: None)
            with self.assertRaises(FileExistsError):
                wrap_extension(app, base, b, lambda _: None)
            self.assertEqual(b.read_bytes(), b"b")


    def test_split_beeware_device_support_layout(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            support = root / "support"
            xc = support / "Python.xcframework"
            stdlib = xc / "lib" / "python3.13"
            (stdlib / "encodings").mkdir(parents=True)
            (stdlib / "encodings" / "__init__.py").write_text("")
            (stdlib / "LICENSE.txt").write_text("fixture")
            device = xc / "ios-arm64"
            dynload = device / "lib-arm64" / "python3.13" / "lib-dynload"
            dynload.mkdir(parents=True)
            for name in ("_ssl", "_hashlib", "_socket", "_sqlite3", "zlib"):
                (dynload / (name + ".cpython-313-iphoneos.so")).write_bytes(b"fixture")
            framework = device / "Python.framework"
            framework.mkdir()
            (framework / "Python").write_bytes(b"fixture")
            (support / "VERSIONS").write_text("fixture")
            app = root / "App.app"
            app.mkdir()
            (app / "GarlicTransferIOS").write_bytes(b"fixture")
            with patch("PackageSaveEditorPython.check_device_binary"), patch(
                "PackageSaveEditorPython.wrap_extension",
                side_effect=lambda a, b, c: wrap_extension(a, b, c, lambda _: None),
            ):
                install(support, app)
            self.assertTrue((app / "python/lib/python3.13/encodings/__init__.py").is_file())
            self.assertTrue((app / "Frameworks/_ssl.framework/_ssl").is_file())
            self.assertFalse(list((app / "python").rglob("*.so")))
