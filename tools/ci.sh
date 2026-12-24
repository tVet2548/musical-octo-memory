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
        # Like an Android import, this starts with no disk image beside the root.
        test ! -e "$stage/disks/disk0s1"
        "$fwprep" boot-disk -root "$stage/rootfs" -ikernel "$PWD/build/ikernel"
        IDROID_SMOKE_ROOT="$stage/rootfs" IDROID_SMOKE_ARTIFACTS=build/artifacts/imported \
            tools/03_headless_smoke_test.sh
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
    sudo apt-get install -y patch zlib1g-dev zstd strace
    "$up/scripts/build-fwprep.sh" host
    python3 tools/android-import/test_bundle.py "$up/build/host/fwprep"
    (
        picker_tests=$(mktemp -d)
        trap 'rm -rf -- "$picker_tests"' EXIT
        javac -d "$picker_tests" "$up/app/src/dev/idroid/panel/BundleSelection.java" tools/android-import/BundleSelectionTest.java
        java -cp "$picker_tests" dev.idroid.panel.BundleSelectionTest
    )
    cd "$up"
    "$ANDROID_HOME/cmdline-tools/latest/bin/sdkmanager" 'platforms;android-37.0' 'ndk;29.0.14206865'
    export ANDROID_NDK="$ANDROID_HOME/ndk/29.0.14206865"
    components=$(mktemp -d)
    trap 'rm -rf -- "$components"' EXIT
    reference="$components/iDroid-69cd944f.apk"
    if [[ -n ${IDROID_COMPONENT_APK_URL:-} ]]; then
        curl --fail --location --retry 3 --proto '=https' "$IDROID_COMPONENT_APK_URL" -o "$reference"
    else
        if ! gh api repos/tiann/iDroid/actions/artifacts/17628554763/zip > "$components/upstream.zip" 2>/dev/null; then
            echo "Using public artifact mirror; the same pinned digests still apply."
            curl --fail --location --retry 3 --proto '=https' \
                https://nightly.link/tiann/iDroid/actions/artifacts/17628554763.zip -o "$components/upstream.zip"
        fi
        printf '%s  %s\n' 372e5f1cdb00ec1b5dd9d5fcf94c901bb3004baf31b784261371053b0a91011e \
            "$components/upstream.zip" | sha256sum -c -
        unzip -p "$components/upstream.zip" iDroid-69cd944f.apk > "$reference"
    fi
    python3 ../../tools/apk_components.py "$reference" --stage build
    scripts/build.sh
    VERSION_NAME="a17-${rev:0:8}" scripts/build-apk.sh 2>&1 | tee build/apk.log
    if grep '^build-apk.sh: no' build/apk.log; then
        echo 'Incomplete APK build' >&2
        exit 1
    fi
    unzip -t build/apk/idroid.apk
    python3 ../../tools/apk_components.py "$reference" --verify build/apk/idroid.apk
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
