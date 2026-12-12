#!/usr/bin/env python3
"""IPA checks and stable signing-app source inspired by GarlicTransfer Enhanced."""
import argparse
import datetime
import hashlib
import json
import plistlib
import re
import stat
import subprocess
import zipfile
from pathlib import Path

BUNDLE = "dev.garlictransfer.ios"
VERSION = re.compile(r"(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)")
MIB = 1024 * 1024

def require(ok, message):
    if not ok:
        raise ValueError(message)

def digest(path):
    with path.open("rb") as f:
        return hashlib.file_digest(f, "sha256").hexdigest()

def validate(path, version, build, *, diagnostic_catalog=None):
    require(VERSION.fullmatch(version), "Invalid marketing version")
    require(re.fullmatch(r"[1-9][0-9]*", build), "Invalid build number")
    require(path.name in (f"GarlicTransfer-iOS-{version}.ipa", f"GarlicTransfer-iOS-{version}-b{build}.ipa"), "IPA filename/version mismatch")
    require(0 < path.stat().st_size <= 128*MIB, "IPA empty or exceeds updater's 128 MiB limit")
    with zipfile.ZipFile(path) as archive:
        names, apps = set(), set()
        expanded = 0
        for item in archive.infolist():
            name = item.filename.rstrip("/")
            parts = name.split("/")
            require(parts[0] == "Payload" and all(p not in ("", ".", "..") for p in parts)
                    and "\\" not in name and ":" not in name, "Unsafe or unexpected IPA path")
            require(name.casefold() not in names, "Duplicate or case-conflicting IPA path")
            names.add(name.casefold())
            mode = item.external_attr >> 16
            require(not stat.S_ISLNK(mode), "IPA contains symbolic links")
            require(stat.S_IFMT(mode) in (0, stat.S_IFDIR, stat.S_IFREG), "Unsupported IPA file type")
            if len(parts) >= 2:
                require(parts[1].endswith(".app"), "Unexpected Payload entry")
                apps.add(parts[1])
            require(not re.search(r"\.(p12|mobileprovision|key|pem|db|sqlite|sqlite3)$", name, re.I),
                    "Unexpected credential or database in IPA")
            expanded += item.file_size
            require(expanded <= 200*MIB, "IPA expansion exceeds the updater's 200 MiB limit")
        require(len(apps) == 1, "IPA must contain exactly one top-level app")
        require(archive.testzip() is None, "IPA ZIP integrity check failed")
        prefix = "Payload/" + next(iter(apps)) + "/"
        if diagnostic_catalog is not None:
            expected = diagnostic_catalog.read_bytes()
            name = prefix + "DiagnosticCatalog.json"
            require(name in archive.namelist() and archive.getinfo(name).file_size == len(expected)
                    and archive.read(name) == expected, "Bundled diagnostic catalog is missing or differs from source")
        require(archive.getinfo(prefix + "Info.plist").file_size <= 65536, "IPA Info.plist exceeds updater limit")
        info = plistlib.loads(archive.read(prefix + "Info.plist"))
        require(info.get("CFBundleIdentifier") == BUNDLE, "Unexpected bundle identifier")
        require(info.get("CFBundleShortVersionString") == version and info.get("GarlicBuildVersion") == version,
                "IPA marketing version mismatch")
        require(info.get("CFBundleVersion") == build and info.get("GarlicBuildNumber") == build,
                "IPA build number mismatch")
        minimum = info.get("MinimumOSVersion", "")
        require(isinstance(minimum, str) and re.fullmatch(r"\d+(?:\.\d+){1,2}", minimum),
                "Missing or invalid minimum iOS version")
        executable = info.get("CFBundleExecutable", "")
        require(isinstance(executable, str) and executable and "/" not in executable
                and prefix + executable in archive.namelist(), "Missing app executable")
        privacy = {}
        for name in archive.namelist():
            if name == prefix + "Info.plist" or (name.startswith(prefix) and name.endswith(".appex/Info.plist")):
                for key, value in plistlib.loads(archive.read(name)).items():
                    if re.fullmatch(r"NS\w+UsageDescription", key):
                        require(isinstance(value, str) and value.strip(), "Invalid privacy description")
                        require(key not in privacy or privacy[key] == value, "Conflicting privacy descriptions")
                        privacy[key] = value
    return info, privacy

def entitlements(app):
    keys = set()
    for bundle in [app] + sorted(app.rglob("*.appex")):
        result = subprocess.run(["/usr/bin/codesign", "-d", "--entitlements", "-", str(bundle)],
                                capture_output=True, check=True)
        if result.stdout.strip():
            value = plistlib.loads(result.stdout)
            require(isinstance(value, dict), "Unexpected entitlement format")
            keys.update(value)
    return sorted(keys)

def source(path, info, privacy, permissions, repo, revision, date=None):
    require(re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", repo), "Invalid repository")
    require(re.fullmatch(r"[a-f0-9]{40}", revision), "Invalid source revision")
    version, build = info["CFBundleShortVersionString"], info["CFBundleVersion"]
    require(VERSION.fullmatch(version) and re.fullmatch(r"[1-9][0-9]*", build), "Invalid stable version/build")
    require(info["CFBundleIdentifier"] == BUNDLE, "Unexpected bundle identifier")
    require(path.name in (f"GarlicTransfer-iOS-{version}.ipa", f"GarlicTransfer-iOS-{version}-b{build}.ipa"), "Unexpected IPA filename")
    site = f"https://github.com/{repo}"
    icon = f"https://raw.githubusercontent.com/{repo}/{revision}/Branding/AngelGarlic.webp"
    date = date or datetime.datetime.now(datetime.timezone.utc).date().isoformat()
    # A full UTC ISO-8601 date also works with clients using strict date decoders.
    if re.fullmatch(r"\d{4}-\d{2}-\d{2}", date):
        date += "T00:00:00Z"
    require(date.endswith("Z"), "Source date must use UTC")
    datetime.datetime.fromisoformat(date.replace("Z", "+00:00"))
    entry = {
        "version": version, "buildVersion": build, "date": date,
        "downloadURL": f"{site}/releases/download/v{version}/{path.name}",
        "size": path.stat().st_size, "sha256": digest(path),
        "minOSVersion": info["MinimumOSVersion"],
        "localizedDescription": f"Stable iOS release. Notes: {site}/releases/tag/v{version}",
    }
    return {
        "name": "GarlicTransfer iOS", "identifier": "dev.garlictransfer.ios.source",
        "subtitle": "PS5 save transfers on iPhone and iPad",
        "description": "Standalone iOS port of GarlicTransfer by jxz4y. Unofficial builds.",
        "website": site, "iconURL": icon, "tintColor": "#40C9D8",
        "apps": [{
            "name": "GarlicTransfer", "bundleIdentifier": BUNDLE, "developerName": "jxz4y",
            "subtitle": "Manage and transfer PS5 saves",
            "localizedDescription": "Download, manage and process PS5 saves. Back up saves before transferring them.",
            "iconURL": icon, "tintColor": "#40C9D8", "category": "utilities",
            "versions": [entry],
            "version": version, "versionDate": date, "versionDescription": entry["localizedDescription"],
            "minOSVersion": entry["minOSVersion"],
            "downloadURL": entry["downloadURL"], "size": entry["size"],
            "appPermissions": {"entitlements": sorted(set(permissions)), "privacy": privacy},
        }], "news": [],
    }

def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("ipa", type=Path)
    p.add_argument("--version", required=True)
    p.add_argument("--build", required=True)
    p.add_argument("--source-output", type=Path)
    p.add_argument("--app-dir", type=Path)
    p.add_argument("--repository")
    p.add_argument("--revision")
    p.add_argument("--diagnostic-catalog", type=Path)
    args = p.parse_args()
    try:
        info, privacy = validate(args.ipa, args.version, args.build, diagnostic_catalog=args.diagnostic_catalog)
        size = args.ipa.stat().st_size
        print(f"IPA validated: {size:,} bytes ({size/MIB:.2f} MiB), SHA-256 {digest(args.ipa)}")
        if size >= 30*MIB:
            print(f"::warning::IPA size is {size/MIB:.2f} MiB (30 MiB review threshold)")
        if args.source_output:
            require(args.app_dir and args.app_dir.is_dir() and args.repository and args.revision,
                    "Source generation requires signed app directory, repository and revision")
            value = source(args.ipa, info, privacy, entitlements(args.app_dir), args.repository, args.revision)
            args.source_output.write_text(json.dumps(value, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
            print("Stable sideload source generated")
    except (ValueError, OSError, KeyError, zipfile.BadZipFile, plistlib.InvalidFileException, subprocess.SubprocessError) as error:
        print(f"::error::IPA distribution validation failed: {error}")
        raise SystemExit(1)

if __name__ == "__main__":
    main()
