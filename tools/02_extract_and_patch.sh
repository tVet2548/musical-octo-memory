#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Run on Linux arm64: fwprep runs the guest's newfs_apfs through ikernel.
set -euo pipefail
cd "$(dirname "$0")/.."

die() { echo "$*" >&2; exit 1; }
[[ $(uname -sm) == 'Linux aarch64' ]] || die 'Firmware preparation requires native ARM64 Linux.'
fwprep=$(command -v "${FWPREP:-fwprep}") || die 'Build scripts/build-fwprep.sh host on ARM64 first.'
ikernel=$(command -v "${IKERNEL:-ikernel}") || die 'Set IKERNEL to the Linux ARM64 ikernel binary.'
ikernel=$(realpath -e "$ikernel")
for target in build/rootfs build/var build/disks; do
    [[ ! -e $target && ! -L $target ]] || die "Refusing to overwrite $target"
done

ipsw=$(python3 tools/01_fetch_ipsw.py --verify)
# fwprep removes its destination on restart. Never point it at an existing guest.
stage=$(mktemp -d "$PWD/build/.prepare.XXXXXXXX")
trap 'rm -rf -- "$stage"' EXIT
root=$stage/root
"$fwprep" install -local-ipsw -firmware "$stage/firmware" -root "$root" \
    -device iPhone14,7 -ikernel "$ikernel" < "$ipsw" 2>&1 | sed -u '/^progress /d'
# fwprep formats a sparse disk beside the guest root; ikernel uses it for
# boot-time APFS checks. Keep it on the same filesystem when publishing.
for file in .system-volume private/var/.data-volume sbin/launchd System/Library/CoreServices/SpringBoard.app/SpringBoard; do
    [[ -f $root/$file ]] || die "Incomplete install: missing $file"
done
[[ -s $stage/disks/disk0s1 ]] || die 'Missing APFS image'
if [[ ${DROP_IPSW_AFTER_INSTALL:-0} == 1 ]]; then
    rm -- "$ipsw"
fi
"$fwprep" locale -root "$root" -languages en,vi -reducemotion yes -reducetransparency yes

# Only drop optional wallpaper proxies that fwprep itself moved aside, OTA
# caches and debug bundles. Preserve signed localizations, PosterBoard's
# active wallpaper and Siri TTS resources (tools/fwprep/{data,launchd}.go).
find -P "$root" -xdev -type d \( -name '*.dSYM' \
    -o -path "$root/private/var/staged_system_apps/.pruned" \
    -o -path "$root/private/var/MobileSoftwareUpdate/Caches" \
    -o -path "$root/private/var/mobile/Library/Caches/com.apple.SoftwareUpdate" \
    \) -prune -exec rm -rf -- {} +

mkdir -p build/artifacts
python3 tools/wallpaper_catalog.py "$root" --prune > "$stage/wallpapers.json"
cp "$stage/wallpapers.json" build/artifacts/wallpapers.json

# GPU compatibility is applied at APK build and driver selection, not to
# the IPSW. Keep the Data volume inside the guest as ikernel expects.
mv -T "$stage/disks" build/disks
mv -T "$root" build/rootfs
ln -sT rootfs/private/var build/var
