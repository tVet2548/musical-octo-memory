#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Stage full iDroid components from a hash-pinned upstream Actions APK."""

import argparse
import hashlib
from pathlib import Path, PurePosixPath
import shutil
from zipfile import ZipFile

REVISION = "69cd944fd1f589cf6ba82047732005a09b909e38"
APK_DIGEST = "02850ac9bdaf0ab5fcbfd043da46c519e8e86683b400702628f538ba598047c2"
ARM = "lib/arm64-v8a/"
ASSETS = {
    "gpu/": "gpu/bundle/", "gpu-watch/": "gpu/bundle-watch/",
    "gpu-mac/": "gpu/bundle-mac/", "camera/": "camera/",
    "airplay/": "guest-airplay/", "audio/": "guest-audio/",
    "audio-mac/": "guest-audio-mac/", "gamepad/": "guest-gamepad/",
    "daemons/idroid-location": "guest-location/idroid-location",
    "daemons/idroid-dns": "guest-dns/idroid-dns",
    "daemons/": "guest-installer/", "daemons-mac/idroid-dns": "guest-dns/idroid-dns-mac",
    "daemons-mac/idroid-mac-input": "guest-installer/idroid-mac-input",
    "share/": "guest-installer/share/",
}
GPU = {
    "libgpuhost.so": "gpu/host/bin/gpu-host",
    "libreims_vgpu.so": "gpu/host/lib/libreims_vgpu.so",
    "libreims_vgpu_compile.so": "gpu/host/bin/reims-vgpu-compile",
    **{name: f"gpu/driver/{name}" for name in (
        "libfile_redirect_hook.so", "libgsl_alloc_hook.so", "libhook_impl.so",
        "libidroid_vulkan.so", "libmain_hook.so", "libvulkan_freedreno.so",
        "libvulkan_panfrost.so",
    )},
}


def payload(apk):
    paths = {ARM + lib: target for lib, target in GPU.items()}
    for name in apk.namelist():
        if name.endswith("/") or not name.startswith("assets/"):
            continue
        source = name.removeprefix("assets/")
        for prefix, target in ASSETS.items():
            if (prefix.endswith("/") and source.startswith(prefix)) or source == prefix:
                paths[name] = target + source[len(prefix):]
                break
    return paths


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("upstream_apk", type=Path)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--stage", type=Path, help="upstream build directory")
    mode.add_argument("--verify", type=Path, help="rebuilt APK")
    args = parser.parse_args()
    with args.upstream_apk.open("rb") as stream:
        if hashlib.file_digest(stream, "sha256").hexdigest() != APK_DIGEST:
            raise SystemExit("Upstream component APK SHA-256 mismatch")
    with ZipFile(args.upstream_apk) as original:
        if original.read("assets/revision.txt").decode().strip() != REVISION:
            raise SystemExit("Upstream components do not match the pinned source revision")
        paths = payload(original)
        if args.stage:
            for name, target in paths.items():
                relative = PurePosixPath(target)
                if relative.is_absolute() or ".." in relative.parts:
                    raise SystemExit(f"Unsafe component path: {target}")
                dest = args.stage / target
                dest.parent.mkdir(parents=True, exist_ok=True)
                with original.open(name) as src, dest.open("wb") as dst:
                    shutil.copyfileobj(src, dst)
            # The signed upstream APK includes the notices for the distributed GPU
            # libraries and drivers. Keep them together instead of guessing licenses.
            (args.stage / "gpu/host/LICENSES.txt").write_bytes(original.read("assets/NOTICES.txt"))
            (args.stage / "gpu/driver/LICENSES.txt").write_text("Driver notices are included above.\n")
        else:
            with ZipFile(args.verify) as rebuilt:
                for name in paths:
                    if not rebuilt.getinfo(name).file_size and original.getinfo(name).file_size:
                        raise SystemExit(f"Empty APK component: {name}")
                    if name.startswith("assets/") and rebuilt.read(name) != original.read(name):
                        raise SystemExit(f"Altered guest component: {name}")
                if b"import-bundle" not in rebuilt.read(ARM + "libfwprep.so"):
                    raise SystemExit("Rebuilt APK is missing the prewarm importer")
        print(f"{'Staged' if args.stage else 'Verified'} {len(paths)} full-build components from {REVISION}")


if __name__ == "__main__":
    main()
