#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail
cd "$(dirname "$0")/.."
up=sandbox/iDroid
rev=69cd944fd1f589cf6ba82047732005a09b909e38
if [[ $1 == fixture ]]; then
    mkdir build/rootfs
    mkdir -p build/rootfs/{private/var,sbin}
    touch build/rootfs/{.system-volume,private/var/.data-volume,sbin/launchd}
    ln -s rootfs/private/var build/var
    IKERNEL="$PWD/tools/panel_fixture.py" tools/03_headless_smoke_test.sh
    tools/04_pack_and_split.sh
    (cd build/release && sha256sum -c SHA256SUMS.txt)
    exit
fi
if [[ $1 == prewarm ]]; then
    [[ $(df -PB1 . | awk 'END{print $4}') -ge 85899345920 ]] || exit 1
    export IKERNEL="$PWD/build/ikernel" FWPREP="$PWD/$up/build/host/fwprep"
    tools/01_fetch_ipsw.py
    tools/02_extract_and_patch.sh
    tools/03_headless_smoke_test.sh
    tools/04_pack_and_split.sh
    exit
fi
git init -q "$up"
git -C "$up" fetch --depth=1 https://github.com/tiann/iDroid.git "$rev"
git -C "$up" checkout --detach "$rev"
tools/01_fetch_ipsw.py --metadata
sudo apt-get update -qq
sudo apt-get install -y ninja-build
case $1 in
android)
    sudo apt-get install -y patch zlib1g-dev zstd
    overlay="$PWD/tools/android-import/upstream.patch"
    if ! git -C "$up" apply --reverse --check "$overlay" 2>/dev/null; then
        git -C "$up" apply "$overlay"
    fi
    cp -R tools/android-import/files/. "$up/"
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
    sudo apt-get install -y g++-14 xvfb xauth xdotool imagemagick python3-pil.imagetk python3-tk mesa-vulkan-drivers aria2 zstd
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
