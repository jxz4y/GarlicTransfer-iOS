#!/usr/bin/env python3
"""Require real icon files and explicit native alternate-icon declarations."""
import argparse
import pathlib
import plistlib
import struct
import zipfile

SIZES = {"60@2x": 120, "60@3x": 180, "76@2x~ipad": 152, "83_5@2x~ipad": 167}
PRIMARY = "GarlicChristmas"
ALTERNATES = {"AngelIcon": "GarlicAngel", "ClassicIcon": "GarlicClassic", "EnhancedIcon": "GarlicEnhanced"}
PREFIXES = (PRIMARY, *ALTERNATES.values())
PNG = b"\x89PNG\r\n\x1a\n"


def require(condition, message):
    if not condition:
        raise ValueError(message)


def entry(prefix, ipad=False):
    names = [prefix + "60"]
    if ipad:
        names += [prefix + "76", prefix + "83_5"]
    return {"CFBundleIconFiles": names, "UIPrerenderedIcon": False}


def prepare(info):
    # Keep the asset-catalogue primary icon name for modern iOS appearances,
    # but supply explicit filename fallbacks. The alternate entry uses the
    # documented CFBundleIconFiles route and matches setAlternateIconName.
    for key, ipad in (("CFBundleIcons", False), ("CFBundleIcons~ipad", True)):
        icons = info.setdefault(key, {})
        primary = icons.get("CFBundlePrimaryIcon", {})
        primary.update(entry(PRIMARY, ipad))
        primary["CFBundleIconName"] = "AppIcon"
        icons["CFBundlePrimaryIcon"] = primary
        for name, prefix in ALTERNATES.items():
            icons.setdefault("CFBundleAlternateIcons", {})[name] = entry(prefix, ipad)
    return info


def verify(info, read):
    for key, ipad in (("CFBundleIcons", False), ("CFBundleIcons~ipad", True)):
        icons = info[key]
        primary = icons["CFBundlePrimaryIcon"]
        require(primary.get("CFBundleIconName") == "AppIcon", "Missing primary asset name")
        require(primary.get("CFBundleIconFiles") == entry(PRIMARY, ipad)["CFBundleIconFiles"],
                "Invalid primary icon filenames for " + key)
        for name, prefix in ALTERNATES.items():
            alternate = icons["CFBundleAlternateIcons"][name]
            require(alternate == entry(prefix, ipad), "Invalid alternate icon entry for " + key + ": " + name)
    for prefix in PREFIXES:
        for suffix, size in SIZES.items():
            name = prefix + suffix + ".png"
            data = read(name)
            require(len(data) >= 33 and data[:8] == PNG and data[12:16] == b"IHDR",
                    "Missing or invalid PNG: " + name)
            width, height = struct.unpack(">II", data[16:24])
            require((width, height) == (size, size), "Wrong dimensions: " + name)
            # PNG color types 0 and 2 have no alpha; the generator renders opaque RGB.
            require(data[25] in (0, 2), "Icon must not have an alpha channel: " + name)


def install_standard_pngs(app, source, info):
    # Xcode's CopyPNGFile may transform a standard PNG into CgBI.
    # Restore only the generated, verified icon files before signing.
    # This also keeps the finished IPA compatible with standard PNG readers.
    verify(info, lambda name: (source / name).read_bytes())
    for prefix in PREFIXES:
        for suffix in SIZES:
            name = prefix + suffix + ".png"
            (app / name).write_bytes((source / name).read_bytes())
    verify(info, lambda name: (app / name).read_bytes())


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument("--prepare-app", type=pathlib.Path)
    group.add_argument("--ipa", type=pathlib.Path)
    parser.add_argument("--source-dir", type=pathlib.Path, default=pathlib.Path("App/Resources"))
    args = parser.parse_args()
    if args.prepare_app:
        app = args.prepare_app
        plist = app / "Info.plist"
        info = prepare(plistlib.loads(plist.read_bytes()))
        install_standard_pngs(app, args.source_dir, info)
        plist.write_bytes(plistlib.dumps(info, fmt=plistlib.FMT_BINARY))
    else:
        with zipfile.ZipFile(args.ipa) as archive:
            plists = [name for name in archive.namelist()
                      if name.startswith("Payload/") and name.endswith(".app/Info.plist")
                      and name.count("/") == 2]
            require(len(plists) == 1, "Expected one top-level app plist")
            prefix = plists[0].rsplit("/", 1)[0] + "/"
            verify(plistlib.loads(archive.read(plists[0])), lambda name: archive.read(prefix + name))
            for icon in PREFIXES:
                for suffix in SIZES:
                    name = icon + suffix + ".png"
                    require(archive.read(prefix + name) == (args.source_dir / name).read_bytes(),
                            "Packaged icon differs from generated source: " + name)
    print(f"Verified primary and alternate icon metadata and all {len(PREFIXES) * len(SIZES)} physical PNG files")


if __name__ == "__main__":
    main()
