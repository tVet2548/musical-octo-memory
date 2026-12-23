#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Run after ikernel and all guest processes have stopped.
set -euo pipefail
export LC_ALL=C
cd "$(dirname "$0")/../build"
[[ -d rootfs && ! -L rootfs && ! -L rootfs/private && ! -L rootfs/private/var &&
   -L var && var -ef rootfs/private/var && -f rootfs/.system-volume &&
   -f var/.data-volume && -f rootfs/sbin/launchd ]] ||
    { echo 'Incomplete firmware or unexpected Data volume layout' >&2; exit 1; }
[[ ! -e release && ! -L release ]] || { echo 'Move previous build/release first' >&2; exit 1; }
stage=$(mktemp -d .release.XXXXXXXX)
trap 'rm -rf -- "$stage"' EXIT
prefix=idroid_a17_prewarmed.tar.zst.part
# Rewrite member and hard-link names, never guest symlink targets. Stream to
# split so the runner only needs space for one copy of the compressed data.
tar --numeric-owner --xattrs --xattrs-include='*' --selinux -Sp \
    --transform='flags=rh;s,^rootfs/private/var\(/\|$\),var\1,' \
    -cf - rootfs |
    zstd -T0 -15 -c |
    split -b 1900M -d -a 3 - "$stage/$prefix"
(cd "$stage" && sha256sum "${prefix}"* > SHA256SUMS.txt)
mv -T "$stage" release
