import plistlib
import tempfile
import unittest
from pathlib import Path
from PackageSaveEditorPython import wrap_extension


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
