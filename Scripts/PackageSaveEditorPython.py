#!/usr/bin/env python3
"""Install the reviewed ARM64 CPython runtime into a developer app before signing.

No editor code, third-party wheels or game artwork are installed by this script.
The caller must verify the pinned support archive before extraction.
"""
import argparse
import json
import plistlib
import re
import shutil
import subprocess
from pathlib import Path

VERSION = "3.13"
SUPPORT = "3.13-b19"
DIGEST = "f1d27dc103e12726381d23e564dca490ebd5ded1ef3d207dce8cdd2deff1dbb7"


def check_device_binary(path):
    subprocess.run(["xcrun", "lipo", str(path), "-verify_arch", "arm64"], check=True)
    result = subprocess.check_output(["xcrun", "vtool", "-show-build", str(path)], text=True)
    platforms = re.findall(r"^\s*platform\s+(\S+)", result, re.M)
    if not platforms or any(p not in ("IOS", "2") for p in platforms):
        raise ValueError(f"Not an iPhoneOS binary: {path}")
    for version in re.findall(r"^\s*minos\s+([0-9.]+)", result, re.M):
        parts = tuple(map(int, version.split(".")))
        if parts > (17, 0, 0):
            raise ValueError(f"Requires newer iOS: {path}")


def wrap_extension(app, base, extension, verify=check_device_binary):
    relative = extension.relative_to(base)
    name = ".".join((*relative.parts[:-1], relative.name.split(".")[0]))
    if not re.fullmatch(r"[A-Za-z0-9_.]+", name):
        raise ValueError("Invalid extension module name")
    framework = app / "Frameworks" / (name + ".framework")
    framework.mkdir(parents=True, exist_ok=False)
    verify(extension)
    binary = framework / name
    extension.rename(binary)
    marker = extension.with_suffix(".fwork")
    marker.write_text(binary.relative_to(app).as_posix() + "\n", encoding="utf-8")
    (framework / (name + ".origin")).write_text(
        marker.relative_to(app).as_posix() + "\n", encoding="utf-8")
    info = {
        "CFBundleExecutable": name,
        "CFBundleIdentifier": "dev.garlictransfer.ios.python." + name.replace("_", "-"),
        "CFBundleName": name,
        "CFBundlePackageType": "FMWK",
        "CFBundleVersion": "1",
        "CFBundleShortVersionString": "1.0",
        "CFBundleInfoDictionaryVersion": "6.0",
        "CFBundleSupportedPlatforms": ["iPhoneOS"],
        "MinimumOSVersion": "17.0",
    }
    (framework / "Info.plist").write_bytes(plistlib.dumps(info))
    return framework


def install(support, app):
    xc = support / "Python.xcframework"
    slice_ = xc / "ios-arm64"
    source_framework = slice_ / "Python.framework"
    # BeeWare stores shared pure Python modules separately from device binaries.
    stdlib = xc / "lib" / ("python" + VERSION)
    device_dynload = slice_ / "lib-arm64" / ("python" + VERSION) / "lib-dynload"
    if not (app / "GarlicTransferIOS").is_file():
        raise ValueError("Expected the built GarlicTransfer iOS application")
    if not (stdlib / "encodings" / "__init__.py").is_file():
        raise ValueError("Shared Python standard library missing: " + str(stdlib))
    if not device_dynload.is_dir():
        raise ValueError("Device Python extensions missing: " + str(device_dynload))
    if not (stdlib / "LICENSE.txt").is_file():
        raise ValueError("Python standard library license missing")
    if (app / "python").exists() or (app / "Frameworks" / "Python.framework").exists():
        raise ValueError("Refusing to replace an existing runtime")
    check_device_binary(source_framework / "Python")
    target = app / "Frameworks" / "Python.framework"
    shutil.copytree(source_framework, target, ignore=shutil.ignore_patterns(
        "Headers", "Modules", "_CodeSignature"))
    home = app / "python" / "lib" / ("python" + VERSION)
    shutil.copytree(stdlib, home, ignore=shutil.ignore_patterns(
        "__pycache__", "*.pyc", "*.pyo", "*.a", "config-*", "test", "tests",
        "ensurepip", "idlelib", "tkinter", "turtledemo", "site-packages"))
    dynload = home / "lib-dynload"
    shutil.copytree(device_dynload, dynload, ignore=shutil.ignore_patterns("__pycache__", "*.pyc"))
    extensions = sorted(dynload.rglob("*.so"))
    if not extensions:
        raise ValueError("Device standard library extensions missing")
    for extension in extensions:
        wrap_extension(app, dynload, extension)
    for required in ("_ssl", "_hashlib", "_socket", "_sqlite3", "zlib"):
        if not (app / "Frameworks" / (required + ".framework") / required).is_file():
            raise ValueError("Required Python extension missing: " + required)
    for path in home.rglob("*"):
        if path.is_symlink() or (path.is_file() and path.suffix in (".so", ".dylib", ".a")):
            raise ValueError(f"Unexpected binary or link in Python library: {path}")
    notices = app / "PythonRuntimeNotices"
    notices.mkdir()
    shutil.copy2(home / "LICENSE.txt", notices / "CPython-LICENSE.txt")
    shutil.copy2(support / "VERSIONS", notices / "VERSIONS")
    (notices / "SOURCE.txt").write_text(
        "Python Apple Support " + SUPPORT + "\n"
        "https://github.com/beeware/Python-Apple-support/tree/" + SUPPORT + "\n"
        "https://github.com/python/cpython/tree/v3.13.18\n"
        "Pinned support archive SHA-256: " + DIGEST + "\n"
        "Developer runtime only. No Save Garage code is included.\n",
        encoding="utf-8")
    manifest = {"support": SUPPORT, "archive_sha256": DIGEST,
                "python": VERSION, "extension_count": len(extensions),
                "editor_ready": False}
    (notices / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n")
    print(f"Installed CPython {VERSION} with {len(extensions)} device extensions")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("support", type=Path)
    parser.add_argument("app", type=Path)
    args = parser.parse_args()
    install(args.support.resolve(), args.app.resolve())
