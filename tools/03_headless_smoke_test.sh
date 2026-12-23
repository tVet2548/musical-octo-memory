#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build/artifacts/screenshots
rm -f build/artifacts/screenshots/frame_0[1-5].png
exec > >(tee build/artifacts/fps_boot.log) 2>&1
[[ $(uname -m) == aarch64 ]] || { echo "Native ARM64 Linux required"; exit 1; }
[[ -f build/rootfs/.system-volume && -f build/rootfs/private/var/.data-volume ]] ||
    { echo "Missing fwprep volumes"; exit 1; }

# Only dynamically linked Linux probes can consume this profile.
if [[ -d build/spoof_fs ]]; then
    for name in proc/cpuinfo proc/version proc/sys/kernel/osrelease system/build.prop; do
        test -s "build/spoof_fs/$name"
    done
    grep -Fx 'ro.product.model=SM-A176B' build/spoof_fs/system/build.prop
    test -s build/libspoof_a17.so
    LD_PRELOAD="$PWD/build/libspoof_a17.so" uname -rm
fi

# Linux ikernel has a CPU panel, not an Android Vulkan host. Bridge real
# panel messages to X11 and send X pointer events back over that same link.
icd=/usr/share/vulkan/icd.d/lvp_icd.aarch64.json
[[ -f $icd ]] || icd=/usr/share/vulkan/icd.d/lvp_icd.json
test -s "$icd"
# Stop guests that created new process groups before the archive is read.
unit="idroid-$(cat /proc/sys/kernel/random/uuid).scope"
trap 'sudo systemctl stop "$unit" 2>/dev/null || true' EXIT
sudo systemd-run --scope --unit="$unit" -p MemoryMax=4500M -p CPUQuota=400% \
    sudo -u "$(id -un)" env VK_DRIVER_FILES="$icd" VK_ICD_FILENAMES="$icd" GALLIUM_HUD=fps \
    PYTHONPATH="$PWD/sandbox/iDroid/tools" \
    xvfb-run -n 99 -s '-screen 0 1080x2340x24 -nolisten tcp' \
    /usr/bin/python3 -u - "${IKERNEL:-build/ikernel}" <<'PY'
import os
from pathlib import Path
import signal
import socket
import subprocess as sp
import sys
import tempfile
import time
import tkinter as tk

from PIL import Image, ImageTk
import panel

window = tk.Tk()
window.overrideredirect(True)
window.geometry("1080x2340+0+0")
screen = tk.Label(window, borderwidth=0, highlightthickness=0, bg="black")
screen.pack(fill="both", expand=True)
clock = time.monotonic
scope = Path("/sys/fs/cgroup") / Path("/proc/self/cgroup").read_text().strip().split("::")[1].lstrip("/")


def healthy():
    if guest.poll() is not None:
        sys.exit(f"ikernel exited: {guest.returncode}")
    if "oom_kill 0" not in (scope / "memory.events").read_text().splitlines():
        sys.exit("OOM in smoke scope")


def springboard():
    for pid in (scope / "cgroup.procs").read_text().split():
        try:
            if (Path("/proc") / pid / "comm").read_text().strip() == "SpringBoard":
                return True
        except ProcessLookupError:
            continue
        except FileNotFoundError:
            continue
    return False


def capture():
    frames = panel.Frames(link)
    frames.start()
    touches = []

    def touch(event, phase):
        panel.touch(link, phase, event.x / 1080, event.y / 2340)
        touches.append(phase)

    for phase, event in enumerate(("<ButtonPress-1>", "<B1-Motion>", "<ButtonRelease-1>")):
        window.bind(event, lambda e, p=phase: touch(e, p))
    shown = 0
    start = None
    index = 1
    while True:
        healthy()
        window.update()
        if frames.closed:
            sys.exit("panel link closed")
        with frames.cond:
            current, count = frames.last, frames.count
        if shown < count:
            w, h, seq, rgba = current
            frame = Image.frombytes("RGBA", (w, h), rgba).convert("RGB")
            screen.image = ImageTk.PhotoImage(frame.resize((1080, 2340)))
            screen.configure(image=screen.image)
            window.update()
            shown = count
        if start is None:
            if clock() >= deadline:
                sys.exit("No live SpringBoard panel within 120s")
            if shown and springboard():
                print(f"SpringBoard running; panel frame {seq}")
                start = clock()
        elif clock() >= start + 3 + 4 * (index - 1):
            path = f"build/artifacts/screenshots/frame_{index:02}.png"
            print(f"{path}: panel seq={seq}, frames={shown}, avg fps={shown/(clock()-boot):.2f}")
            sp.run(["import", "-window", "root", "-display", ":99", path], check=True, timeout=10)
            if float(sp.check_output(["identify", "-format", "%[fx:maxima]", path])) == 0:
                sys.exit("Black panel")
            if index == 3:
                before = shown, frame.tobytes()
                sp.run("xdotool mousemove 540 1800 mousedown 1 mousemove 540 600 mouseup 1".split(),
                       check=True, timeout=5)
            if index == 4 and (touches[:2] != [0, 1] or touches[-1] != 2 or shown <= before[0] or frame.tobytes() == before[1]):
                sys.exit("No visible swipe response")
            if index == 5:
                healthy()
                return
            index += 1
        time.sleep(.025)


with tempfile.TemporaryDirectory() as tmp, socket.socket(socket.AF_UNIX) as link:
    address = tmp + "/panel"
    boot = clock()
    deadline = boot + 120
    guest = sp.Popen([sys.argv[1], "--root", os.path.abspath("build/rootfs"),
                      "--panel-socket", address, "--refresh", "60", "/sbin/launchd"],
                     start_new_session=True, stdin=sp.DEVNULL)
    try:
        while True:
            healthy()
            try:
                link.connect(address)
                break
            except (FileNotFoundError, ConnectionRefusedError):
                if clock() >= deadline:
                    sys.exit("Timed out connecting to ikernel")
                time.sleep(.1)
        capture()
    finally:
        try:
            os.killpg(guest.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        guest.wait()
PY
