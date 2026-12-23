#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail
cd "$(dirname "$0")/.."
up=sandbox/iDroid
rev=69cd944fd1f589cf6ba82047732005a09b909e38
case ${1:-} in
    prepare)
        export FWPREP="$PWD/$up/build/host/fwprep" IKERNEL="$PWD/build/ikernel"
        mkdir -p build/artifacts
        exec > >(tee build/artifacts/prepare.log) 2>&1
        df -h .
        grep -m1 '^Features' /proc/cpuinfo
        sha256sum "$IKERNEL" "$FWPREP"
        tools/01_fetch_ipsw.py
        tools/02_extract_and_patch.sh
        df -h .
        exit ;;
    pack)
        test -s build/rootfs/private/var/mobile/Library/SpringBoard/IconState.plist
        tools/04_pack_and_split.sh
        cd build/release
        sha256sum -c SHA256SUMS.txt
        exit ;;
    import-check)
        # Replay the APK helper's verify and extract passes on the actual ARM64 bundle.
        # This tests the native import engine, not Android Uri grants or SELinux.
        exec > >(tee build/artifacts/import.log) 2>&1
        stage=$(mktemp -d "$PWD/build/.import-check.XXXXXXXX")
        trap 'chmod -R u+rwX "$stage"; rm -rf -- "$stage"' EXIT
        fwprep="$PWD/$up/build/host/fwprep"
        parts=(build/release/idroid_a17_prewarmed.tar.zst.part*)
        args=(import-bundle -version 27.2.1 -build 24B156)
        cat -- "${parts[@]}" | "$fwprep" "${args[@]}"
        cat -- "${parts[@]}" | "$fwprep" "${args[@]}" -stage "$stage"
        for file in sbin/launchd System/Library/CoreServices/SystemVersion.plist \
                    private/var/mobile/Library/SpringBoard/IconState.plist; do
            cmp "build/rootfs/$file" "$stage/rootfs/$file"
        done
        echo 'Real prewarm bundle verified and extracted; restored launchd, SystemVersion and IconState match.'
        python3 tools/wallpaper_catalog.py "$stage/rootfs" > "$stage/wallpapers.json"
        cmp build/artifacts/wallpapers.json "$stage/wallpapers.json"
        echo 'All eight wallpaper designs and their assets survived archive import.'
        exit ;;
    linux|android) ;;
    *) echo "Usage: $0 android|linux|prepare|pack|import-check" >&2; exit 2 ;;
esac
git init -q "$up"
git -C "$up" fetch --depth=1 https://github.com/tiann/iDroid.git "$rev"
git -C "$up" checkout --detach "$rev"
overlay="$PWD/tools/android-import/upstream.patch"
if ! git -C "$up" apply --reverse --check "$overlay" 2>/dev/null; then
    git -C "$up" apply "$overlay"
fi
cp -R tools/android-import/files/. "$up/"
tools/01_fetch_ipsw.py --metadata
sudo apt-get update -qq
sudo apt-get install -y ninja-build
case $1 in
android)
    sudo apt-get install -y patch zlib1g-dev zstd
    "$up/scripts/build-fwprep.sh" host
    python3 tools/android-import/test_bundle.py "$up/build/host/fwprep"
    cd "$up"
    "$ANDROID_HOME/cmdline-tools/latest/bin/sdkmanager" 'platforms;android-37.0' 'ndk;29.0.14206865'
    export ANDROID_NDK="$ANDROID_HOME/ndk/29.0.14206865"
    scripts/build.sh
    scripts/build-apk.sh
    unzip -t build/apk/idroid.apk 'lib/arm64-v8a/libikernel.so' 'lib/arm64-v8a/libfwprep.so'
    ;;
linux)
    if [[ ${RUNNER_ENVIRONMENT:-} == github-hosted && $(uname -m) == aarch64 ]]; then
        # Only the disposable Linux runner needs room for a full local IPSW.
        sudo rm -rf -- /usr/local/lib/android/sdk /usr/share/dotnet /opt/ghc /usr/local/.ghcup
    fi
    sudo apt-get install -y patch zlib1g-dev g++-14 xvfb xauth xdotool imagemagick python3-pil.imagetk python3-tk tesseract-ocr-eng tesseract-ocr mesa-vulkan-drivers aria2 zstd
    CXX=g++-14 cmake -S "$up" -B build -G Ninja -DCMAKE_BUILD_TYPE=RelWithDebInfo
    cmake --build build --target ikernel
    "$up/scripts/build-fwprep.sh" host
    cc -Wall -Wextra -Werror -shared -fPIC tools/spoof_env.c -ldl -o build/libspoof_a17.so
    cc -Wall -Wextra -Werror tools/probe.c -o build/probe
    profile=$(mktemp -d)
    trap 'rm -rf "$profile"' EXIT
    mkdir -p "$profile/proc/sys/kernel" "$profile/system"
    echo fixture | tee "$profile"/{proc/cpuinfo,proc/version,proc/sys/kernel/osrelease,system/build.prop}
    A17_PROFILE="$profile" LD_PRELOAD="$PWD/build/libspoof_a17.so" build/probe
    ;;
*) exit 2 ;;
esac
