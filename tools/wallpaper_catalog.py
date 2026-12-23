#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Keep eight stock designs from the iOS 27.2.1 iPhone firmware catalog."""

import argparse
import hashlib
import json
from pathlib import Path
import plistlib
import shutil
import stat

COLLECTIONS = {
    "iPhone-D27-D28": {7500: "iPhone 14 Midnight", 7505: "iPhone 14 Starlight",
                      7545: "iPhone 14 Blue", 7550: "iPhone 14 Purple"},
    "Clownfish~iphone": {7420: "Clownfish"},
    "iOS_17~iphone": {7565: "iOS 17"},
    "Bokeh": {5010: "Multicolored Bokeh"},
    "Stripe": {7390: "Blue Stripe"},
}


def read_plist(path):
    with path.open("rb") as stream:
        return plistlib.load(stream)


def catalog(root, prune=False):
    base = root / "Library/Wallpaper/Collections"
    # Do not silently apply these pinned rules to another firmware catalog.
    expected = {f"{collection}.wallpaperCollection" for collection in COLLECTIONS}
    actual = {p.name for p in base.glob("*.wallpaperCollection")}
    if actual != expected:
        raise ValueError(f"Unexpected stock wallpaper collections: {sorted(actual ^ expected)}")
    staged = []
    for name, keep in COLLECTIONS.items():
        group = base / f"{name}.wallpaperCollection"
        meta = group / "WallpaperCollection.plist"
        info = read_plist(meta)
        entries = []
        for path in sorted((group / "Wallpapers").iterdir()):
            if path.is_symlink() or not path.is_dir() or path.suffix != ".wallpaper":
                raise ValueError(f"Unexpected stock wallpaper entry: {path}")
            ident = read_plist(path / "Wallpaper.plist")["identifier"]
            entries.append((ident, path))
        ids = {ident for ident, _ in entries}
        order = info["order"]
        if info["source"] != "Apple" or set(order) != ids or not keep.keys() <= ids:
            raise ValueError(f"Wallpaper collection no longer matches the pinned layout: {name}")
        if not prune and ids != keep.keys():
            raise ValueError(f"Wrong retained designs in {name}: {sorted(ids)}")
        staged.append((meta, info, keep, entries))
    # Validate all collections before any pruning. The caller commits the prepared
    # guest only after this step; failures leave the active root untouched.
    for meta, info, keep, entries in staged:
        if prune:
            old_order = info["order"]
            info["order"] = [ident for ident in old_order if ident in keep]
            if old_order != info["order"]:
                # Rewrite the existing app-owned inode, preserving guest xattrs.
                mode = stat.S_IMODE(meta.stat().st_mode)
                meta.chmod(mode | stat.S_IWUSR)
                try:
                    meta.write_bytes(plistlib.dumps(info, fmt=plistlib.FMT_BINARY, sort_keys=False))
                finally:
                    meta.chmod(mode)
            for ident, path in entries:
                if ident not in keep:
                    shutil.rmtree(path)
    files = {}
    for path in sorted(base.rglob("*")):
        if path.is_symlink():
            raise ValueError(f"Unexpected wallpaper symlink: {path}")
        if path.is_file():
            with path.open("rb") as stream:
                files[path.relative_to(base).as_posix()] = hashlib.file_digest(stream, "sha256").hexdigest()
    return {"designs": {str(i): n for entries in COLLECTIONS.values() for i, n in entries.items()},
            "sha256": files}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path)
    parser.add_argument("--prune", action="store_true")
    args = parser.parse_args()
    print(json.dumps(catalog(args.root, args.prune), indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
