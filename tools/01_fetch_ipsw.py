#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Fetch the full local-import IPSW for the pinned iDroid phone profile."""

import argparse
import hashlib
import json
import subprocess
import sys
from pathlib import Path

# Device.PHONE in tiann/iDroid 69cd944f, cross-checked against Apple's
# Content-Length and x-amz-meta-digest-sha256. Update together with fwprep.
NAME = "iPhone14,7_27.2.1_24B156_Restore.ipsw"
URL = "https://updates.cdn-apple.com/2026FallFCS/c88fcdd7-5c0b-4f57-81f3-42fc081327fc/" + NAME
SIZE = 11_435_790_353
SHA256 = "ebff2c5b5f11cf3d77fae9e1e3d245548e46b741cfc39d121ba1f1e87f56f854"
DEST = Path(__file__).resolve().parents[1] / "build" / "firmware" / NAME


def verify(path: Path) -> None:
    if path.is_symlink() or not path.is_file() or path.stat().st_size != SIZE:
        sys.exit(f"Missing, unsafe or incorrectly sized IPSW: {path}")
    with path.open("rb") as stream:
        if hashlib.file_digest(stream, "sha256").hexdigest() != SHA256:
            sys.exit(f"IPSW SHA-256 mismatch; remove corrupt download: {path}")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--metadata", action="store_true", help="print pinned metadata only")
    mode.add_argument("--verify", action="store_true", help="check local IPSW only")
    args = parser.parse_args()
    if args.metadata:
        print(json.dumps(dict(url=URL, size=SIZE, sha256=SHA256)))
        return

    if args.verify or DEST.exists():
        verify(DEST)
    else:
        DEST.parent.mkdir(parents=True, exist_ok=True)
        partial = DEST.with_suffix(".ipsw.partial")
        if partial.is_symlink():
            sys.exit(f"Refusing symlink: {partial}")
        subprocess.run([
            "aria2c", "--no-conf", "-x", "16", "-s", "16", "--continue=true",
            "--auto-file-renaming=false", "--file-allocation=none",
            "--max-tries=5", "--retry-wait=5",
            "-d", str(DEST.parent), "-o", partial.name, URL,
        ], check=True)
        verify(partial)
        partial.replace(DEST)
    print(DEST)


if __name__ == "__main__":
    main()
