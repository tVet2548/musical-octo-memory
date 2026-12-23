#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Boot the prepared iPhone guest and mirror ikernel's CPU panel to X11.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build/artifacts/screenshots
rm -f build/artifacts/screenshots/frame_*.png
exec > >(tee build/artifacts/fps_boot.log) 2>&1

[[ $(uname -m) == aarch64 ]] || { echo "Native ARM64 Linux required"; exit 1; }
[[ -x build/ikernel && ${IKERNEL:-build/ikernel} -ef build/ikernel ]] ||
    { echo "Expected the Linux ikernel built by CMake"; exit 1; }
for path in .system-volume private/var/.data-volume sbin/launchd \
    System/Library/CoreServices/SpringBoard.app/SpringBoard; do
    [[ -f build/rootfs/$path ]] || { echo "Missing guest file: $path"; exit 1; }
done
sha256sum build/ikernel build/rootfs/sbin/launchd
git -C sandbox/iDroid rev-parse HEAD

# Only dynamically linked Linux probes can consume this profile.
if [[ -d build/spoof_fs ]]; then
    for name in proc/cpuinfo proc/version proc/sys/kernel/osrelease system/build.prop; do
        test -s "build/spoof_fs/$name"
    done
    grep -Fx 'ro.product.model=SM-A176B' build/spoof_fs/system/build.prop
    test -s build/libspoof_a17.so
    LD_PRELOAD="$PWD/build/libspoof_a17.so" uname -rm
fi

# A guest can start new sessions, so killing the launchd process group alone
# is insufficient. Stop its entire scope before releasing the root to tar.
unit="idroid-$(cat /proc/sys/kernel/random/uuid).scope"
stop_guest() {
    if sudo systemctl is-active --quiet "$unit"; then
        sudo systemctl stop "$unit"
    fi
}
trap stop_guest EXIT
sudo systemd-run --scope --unit="$unit" -p MemoryMax=4500M -p CPUQuota=400% \
    sudo -u "$(id -un)" env PYTHONPATH="$PWD/sandbox/iDroid/tools" \
    xvfb-run -n 99 -s '-screen 0 1080x2340x24 -nolisten tcp' \
    /usr/bin/python3 -u - <<'PY'
import os
from pathlib import Path
import signal
import socket
import subprocess as sp
import sys
import tempfile
import time
import tkinter as tk

from PIL import Image, ImageChops, ImageTk
import panel

kernel = Path("build/ikernel").resolve()
root = Path("build/rootfs").resolve()
icons = root / "private/var/mobile/Library/SpringBoard/IconState.plist"
scope = Path("/sys/fs/cgroup") / Path("/proc/self/cgroup").read_text().strip().split("::")[1].lstrip("/")
clock = time.monotonic
window = tk.Tk()
window.overrideredirect(True)
window.geometry("1080x2340+0+0")
screen = tk.Label(window, borderwidth=0, highlightthickness=0, bg="black")
screen.pack(fill="both", expand=True)


def healthy():
    if "oom_kill 0" not in (scope / "memory.events").read_text().splitlines():
        sys.exit("OOM in smoke scope")
    if guest.poll() is not None:
        sys.exit(f"ikernel exited: {guest.returncode}")


def springboard():
    # kernel/proc.cpp names the host process after the current guest executable.
    for pid in (scope / "cgroup.procs").read_text().split():
        proc = Path("/proc") / pid
        try:
            if (proc / "comm").read_text().strip() == "SpringBoard" and (proc / "exe").samefile(kernel):
                return pid
        except (ProcessLookupError, FileNotFoundError):
            continue
    return None


def content(image):
    # Exclude a solid test card, black display, and monochrome boot logo.
    sample = image.convert("RGB").resize((72, 156))
    if sample.getcolors(64) is not None:
        return False
    return max(sample.convert("L").histogram()) < 0.95 * sample.width * sample.height


def swipe():
    # Keep feeding Tk while xdotool generates intermediate motion samples.
    cmd = ["xdotool", "mousemove", "540", "1800", "mousedown", "1"]
    for y in range(1740, 599, -60):
        cmd.extend(["sleep", "0.016", "mousemove", "540", str(y)])
    with sp.Popen(cmd + ["mouseup", "1"]) as sender:
        limit = clock() + 5
        while sender.poll() is None:
            window.update()
            if clock() >= limit:
                sender.kill()
                sys.exit("Input injection timed out")
            time.sleep(.005)
        window.update()
        if sender.returncode:
            sys.exit("Input injection failed")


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
    ready = None
    index = 1
    next_probe = next_log = boot
    responded = False
    while True:
        healthy()
        window.update()
        if frames.closed:
            sys.exit(frames.close_reason or "Panel reader stopped")
        with frames.cond:
            current, count = frames.last, frames.count
        if shown < count:
            w, h, seq, rgba = current
            frame = Image.frombytes("RGBA", (w, h), rgba).convert("RGB")
            shown = count
            if ready is not None:
                screen.image = ImageTk.PhotoImage(frame.resize((1080, 2340)))
                screen.configure(image=screen.image)
                window.update()
                if index == 4 and not responded:
                    # Home may settle back to the original page. Inspect the
                    # motion between captures, excluding the status bar clock.
                    diff = ImageChops.difference(before, frame.resize((108, 234)))
                    hist = diff.crop((0, 24, 108, 210)).convert("L").histogram()
                    responded = sum(hist[16:]) > 200
        now = clock()
        if ready is None:
            if now >= next_probe:
                next_probe = now + .5
                pid = springboard()
                warm = icons.is_file() and icons.stat().st_size > 0
                if now >= next_log:
                    next_log = now + 10
                    print(f"Boot +{now-boot:.1f}s: SpringBoard={pid}, IconState={warm}, frames={shown}")
                if not shown and now >= boot + 120:
                    sys.exit("No guest frames within 120s")
                if now >= boot + 600:
                    sys.exit("Home Screen not ready within 10 minutes")
                if shown and pid and warm and content(frame):
                    print(f"SpringBoard pid={pid}, panel {w}x{h}, seq={seq}")
                    ready = now
                    shown = 0  # paint this frame even if the display is now static
            time.sleep(.05)
            continue
        if now >= ready + 3 + 4 * (index - 1):
            if springboard() != pid:
                sys.exit("SpringBoard exited or restarted")
            path = f"build/artifacts/screenshots/frame_{index:02}.png"
            print(f"{path}: panel seq={seq}, frames={shown}, avg fps={shown/(now-boot):.2f}")
            sp.run(["import", "-window", "root", "-display", ":99", path], check=True, timeout=10)
            with Image.open(path) as shot:
                if not content(shot):
                    sys.exit(f"Blank or nearly uniform guest frame: {path}")
            if index == 3:
                before = frame.resize((108, 234))
                swipe()
            if index == 5 and (touches[:2] != [0, 1] or touches[-1] != 2 or not responded):
                sys.exit("No visible swipe response")
            if index == 5:
                healthy()
                return
            index += 1
        time.sleep(.025)


with tempfile.TemporaryDirectory() as tmp, socket.socket(socket.AF_UNIX) as link:
    address = tmp + "/panel"
    boot = clock()
    guest = sp.Popen([kernel, "--root", root, "--panel-socket", address, "--refresh", "60", "/sbin/launchd"],
                     start_new_session=True, stdin=sp.DEVNULL)
    try:
        while True:
            healthy()
            try:
                link.connect(address)
                break
            except (FileNotFoundError, ConnectionRefusedError):
                if clock() >= boot + 120:
                    sys.exit("Timed out connecting to ikernel")
                time.sleep(.1)
        capture()
    finally:
        print((scope / "memory.events").read_text())
        try:
            os.killpg(guest.pid, signal.SIGTERM)
            guest.wait(timeout=5)
        except sp.TimeoutExpired:
            os.killpg(guest.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        guest.wait()
PY
stop_guest
trap - EXIT
sync -f build/rootfs
