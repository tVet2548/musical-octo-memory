#!/data/data/com.termux/files/usr/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Termux: install the debug APK, configure Shizuku rish in PATH, install
# coreutils, diffutils and zstd. Place this script beside trusted parts + SHA256SUMS.txt.
# bash 05_phone_deploy.sh /path/to/static-arm64-gnu-tar
# Android toybox tar cannot be assumed to restore guest user.* attributes.
# The two process-limit settings below persist device-wide (upstream demo.sh).
set -euo pipefail
export LC_ALL=C
die() { echo "$*" >&2; exit 1; }
[[ $# == 1 && -s $1 ]] || die 'Supply a trusted static ARM64 GNU tar with xattr support'
extractor=$(realpath "$1")
cd "$(dirname "$0")"
[[ $(/system/bin/getprop ro.product.model) == SM-A176B ]] || die 'Expected SM-A176B'
prefix=idroid_a17_prewarmed.tar.zst.part
shopt -s nullglob
parts=("${prefix}"*)
(( ${#parts[@]} )) || die 'No archive parts'
for i in "${!parts[@]}"; do
    printf -v expected '%s%03d' "$prefix" "$i"
    [[ ${parts[i]} == "$expected" && -f $expected && ! -L $expected ]] || die "Expected $expected"
done
# Match the entire ordered manifest, including filenames; never use it as a list of paths.
sha256sum "${parts[@]}" | cmp - SHA256SUMS.txt || die 'Manifest mismatch'

pkg=dev.idroid.panel
# Only fixed commands and a validated mktemp basename cross the shell boundary.
app() { rish -c "run-as $pkg sh -ec '$1'"; }
rish -c "am force-stop $pkg" </dev/null
stage=$(app 'mkdir -p files; cd files; test ! -e root; test ! -L root; mktemp -d import.XXXXXXXX' </dev/null)
[[ $stage =~ ^import\.[[:alnum:]]{8}$ ]] || die 'Cannot stage import; need a fresh debug APK and working run-as'
trap 'app "rm -rf files/$stage" </dev/null || true' EXIT
app "cd files/$stage; cat > unpack; chmod 700 unpack; ./unpack --xattrs --version" < "$extractor"

# Inherit Android's app UID and SELinux label. Only guest user.* metadata
# belongs on the phone, including user.idroid.owner and user.idroid.mode.
cat "${parts[@]}" | zstd -dc |
    app "cd files/$stage; mkdir image; ./unpack -C image --no-same-owner --xattrs --xattrs-include=user.\\* --ignore-zeros -Spxf -"

# Publish only after the decompressor and extractor have both exited cleanly.
app "cd files/$stage/image
    for d in rootfs rootfs/private rootfs/sbin var; do
        test -d \$d
        test ! -L \$d
    done
    test -f rootfs/sbin/launchd
    test -f rootfs/.system-volume
    test -f var/.data-volume
    test ! -e rootfs/private/var
    test ! -L rootfs/private/var
    mv var rootfs/private/var
    mv -nT rootfs ../../root
    test ! -e rootfs
    touch ../../setup-by-script" </dev/null

rish -c 'device_config put activity_manager max_phantom_processes 2147483647' </dev/null
rish -c 'settings put global settings_enable_monitor_phantom_procs false' </dev/null ||
    echo 'Vendor declined the optional phantom monitor switch' >&2
rish -c "am start -n $pkg/.MainActivity" </dev/null
