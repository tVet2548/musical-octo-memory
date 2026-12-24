#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Exercise the shipped fwprep command with archives produced by the real packer."""
import errno
import io
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tarfile
import tempfile


def main():
    fwprep = Path(sys.argv[1]).resolve()
    pack = Path(__file__).resolve().parents[1] / "04_pack_and_split.sh"
    with tempfile.TemporaryDirectory() as tmp:
        work = Path(tmp)
        tools = work / "tools"
        tools.mkdir()
        shutil.copy2(pack, tools)
        root = work / "build/rootfs"
        var = root / "private/var"
        spring = root / "System/Library/CoreServices/SpringBoard.app"
        spring.mkdir(parents=True)
        (var / "mobile/Library/SpringBoard").mkdir(parents=True)
        (root / "sbin").mkdir()
        (work / "build/var").symlink_to("rootfs/private/var")
        (root / ".system-volume").touch()
        (var / ".data-volume").touch()
        (var / "mobile/Library/SpringBoard/IconState.plist").write_bytes(plistlib.dumps({}))
        system = spring.parent / "SystemVersion.plist"
        system.write_bytes(plistlib.dumps(
            {"ProductVersion": "27.2.1", "ProductBuildVersion": "24B156"}, fmt=plistlib.FMT_BINARY))
        launchd = root / "sbin/launchd"
        launchd.write_bytes(b"fixture")
        launchd.chmod(0o751)
        os.link(launchd, root / "sbin/launchd-link")
        os.setxattr(launchd, "user.idroid.mode", b"\xff\x00\x22")
        (root / "link").symlink_to("/private/var")
        disk = var / "test.img"
        with disk.open("wb") as f:
            f.write(b"disk")
            f.seek(8 << 20)
            f.write(b"end")

        subprocess.run([tools / pack.name], check=True)
        archive = b"".join(p.read_bytes() for p in sorted((work / "build/release").glob("*.part*")))
        args = [fwprep, "import-bundle", "-version", "27.2.1", "-build", "24B156"]
        subprocess.run(args, input=archive, check=True)
        stage = work / "stage"
        stage.mkdir()
        subprocess.run([*args, "-stage", stage], input=archive, check=True)
        dst = stage / "rootfs"
        assert (dst / "private/var/.data-volume").is_file()
        assert (dst / "sbin/launchd").samefile(dst / "sbin/launchd-link")
        assert (dst / "sbin/launchd").stat().st_mode & 0o777 == 0o751
        assert os.getxattr(dst / "sbin/launchd", "user.idroid.mode") == b"\xff\x00\x22"
        assert os.readlink(dst / "link") == "/private/var"
        restored = dst / "private/var/test.img"
        assert restored.read_bytes() == disk.read_bytes()
        assert restored.stat().st_blocks * 512 < restored.stat().st_size

        # Reproduce Android denying linkat() without changing the app's permissions.
        denied_stage = work / "denied-stage"
        denied_stage.mkdir()
        trace = work / "linkat.log"
        subprocess.run(
            ["strace", "-f", "-e", "trace=linkat", "-e", "inject=linkat:error=EACCES",
             "-o", trace, *args, "-stage", denied_stage],
            input=archive, check=True,
        )
        assert "EACCES (Permission denied) (INJECTED)" in trace.read_text()
        denied_dst = denied_stage / "rootfs"
        # GNU tar may choose either directory entry as the link target.
        original, alias = (denied_dst / "sbin" / name for name in ("launchd", "launchd-link"))
        assert not original.samefile(alias)
        for entry in (original, alias):
            assert entry.read_bytes() == b"fixture"
            assert entry.stat().st_mode & 0o777 == 0o751
            assert entry.stat().st_mtime_ns == (dst / "sbin/launchd").stat().st_mtime_ns
            assert os.getxattr(entry, "user.idroid.mode") == b"\xff\x00\x22"
        refused_stage = work / "no-space-stage"
        refused_stage.mkdir()
        refused = subprocess.run(
            ["strace", "-f", "-e", "trace=linkat", "-e", "inject=linkat:error=ENOSPC",
             *args, "-stage", refused_stage], input=archive, capture_output=True,
        )
        assert refused.returncode != 0 and os.strerror(errno.ENOSPC).lower().encode() in refused.stdout.lower(), refused

        # Exercise the device's boot-disk command after import with no sibling disk.
        (dst / "sbin/newfs_apfs").touch()
        ikernel = work / "formatter-fixture"
        ikernel.write_text("#!/bin/sh\nprintf NXSB | dd of=disks/disk0s1 bs=1 seek=32 conv=notrunc status=none\n")
        ikernel.chmod(0o700)
        disk_args = [fwprep, "boot-disk", "-root", dst, "-ikernel", ikernel]
        subprocess.run(disk_args, check=True)
        image = stage / "disks/disk0s1"
        with image.open("rb") as stream:
            stream.seek(32)
            assert stream.read(4) == b"NXSB"
        ikernel.unlink()
        subprocess.run(disk_args, check=True)  # Existing formatted disk is reused.
        with image.open("r+b") as stream:
            stream.seek(32)
            stream.write(b"FAIL")
        result = subprocess.run(disk_args, capture_output=True)
        assert result.returncode != 0 and b"no APFS superblock" in result.stdout, result

        def rejected(data, message, command=args):
            outcome = subprocess.run(command, input=data, capture_output=True)
            assert outcome.returncode != 0 and message in outcome.stderr, outcome

        rejected(archive[:-1], b"EOF")
        rejected(archive, b"bundle must contain", [*args[:-1], "UNEXPECTED"])
        raw = subprocess.run(["zstd", "-dc"], input=archive, check=True, capture_output=True).stdout
        filtered = io.BytesIO()
        with tarfile.open(fileobj=io.BytesIO(raw)) as src, tarfile.open(fileobj=filtered, mode="w") as dst:
            for member in src:
                if member.name.endswith("/IconState.plist"):
                    continue
                if member.issparse():
                    member = tarfile.TarInfo(member.name)
                    dst.addfile(member)
                else:
                    dst.addfile(member, src.extractfile(member) if member.isfile() else None)
        cold = subprocess.run(["zstd", "-c"], input=filtered.getvalue(), check=True, capture_output=True).stdout
        rejected(cold, b"IconState.plist")

        for parent in ("rootfs/escape", "rootfs/../outside"):
            crafted = io.BytesIO()
            with tarfile.open(fileobj=crafted, mode="w") as tar:
                if parent.endswith("escape"):
                    link = tarfile.TarInfo(parent)
                    link.type = tarfile.SYMTYPE
                    link.linkname = str(work)
                    tar.addfile(link)
                tar.addfile(tarfile.TarInfo(parent + "/written"))
            data = subprocess.run(["zstd", "-c"], input=crafted.getvalue(), check=True, capture_output=True).stdout
            rejected(data, b"parent" if parent.endswith("escape") else b"invalid bundle path")
            assert not (work / "written").exists()


if __name__ == "__main__":
    main()
