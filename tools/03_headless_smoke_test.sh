#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Boot the prepared iPhone guest and mirror ikernel's CPU panel to X11.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build/artifacts/screenshots
rm -f build/artifacts/screenshots/{frame_*,touch-*}.png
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
    sudo -u "$(id -un)" env PYTHONPATH="$PWD/sandbox/iDroid/tools:$PWD/tools" \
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

from PIL import Image, ImageTk
from guest_touch import labels, home_settings, settings_open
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


def capture():
    frames = panel.Frames(link)
    frames.start()
    shown = 0
    deadline = boot + 600
    next_scan = boot
    ready = None
    index = 0
    clicked_at = None
    while True:
        healthy()
        if frames.closed:
            sys.exit(frames.close_reason or "Panel reader stopped")
        window.update()
        with frames.cond:
            current, count = frames.last, frames.count
        now = clock()
        if current is None:
            if now >= boot + 120:
                sys.exit("No guest frames within 120s")
        else:
            w, h, seq, rgba = current
            if (w, h) != (1080, 2340):
                sys.exit(f"Unexpected native guest panel size {w}x{h}")
            if shown != count:
                shown = count
                frame = Image.frombytes("RGBA", (w, h), rgba).convert("RGB")
                screen.image = ImageTk.PhotoImage(frame)
                screen.configure(image=screen.image)
                window.update()

            if now >= next_scan:
                next_scan = now + 3
                if ready is None:
                    pid = springboard()
                    warm = icons.is_file() and icons.stat().st_size > 0
                    if pid and warm and content(frame):
                        frame.save("build/artifacts/screenshots/touch-readiness.png")
                        target = home_settings(labels(frame))
                        if target:
                            ready = now
                            print(f"Home Screen PID={pid}, native panel={w}x{h}, seq={seq} at +{now-boot:.1f}s")
                elif clicked_at is not None and seq != clicked_seq:
                    if settings_open(labels(frame)):
                        if springboard() != pid:
                            sys.exit("SpringBoard restarted during touch verification")
                        frame.save("build/artifacts/screenshots/touch-settings.png")
                        print(f"Touch PASS: Settings controls appeared after tapping its Home Screen icon, seq={seq}")
                        return
                print(f"Boot +{now-boot:.1f}s: frames={shown}, ready={ready is not None}, tapped={clicked_at is not None}")

            if ready is not None and index < 5 and now >= ready + 3 + 4 * index:
                if springboard() != pid or not content(frame):
                    sys.exit("SpringBoard restarted or stopped drawing")
                index += 1
                name = f"build/artifacts/screenshots/frame_{index:02}.png"
                frame.save(name)
                print(f"{name}: panel seq={seq}")
            elif index == 5 and clicked_at is None:
                words = labels(frame)
                target = home_settings(words)
                if not target or settings_open(words):
                    if now >= ready + 60:
                        sys.exit("Home Screen no longer visible before touch")
                    time.sleep(.5)
                    continue
                frame.save("build/artifacts/screenshots/touch-home.png")
                x, y = target
                clicked_at, clicked_seq = clock(), seq
                panel.touch(link, 0, x / w, y / h)
                time.sleep(.12)
                panel.touch(link, 2, x / w, y / h)
                print(f"Tapped Settings at ({x:.0f}, {y:.0f}) on guest panel seq={seq}")

        if clicked_at is not None and now >= clicked_at + 90:
            frame.save("build/artifacts/screenshots/touch-timeout.png")
            sys.exit("Settings controls did not appear after the touch")
        if ready is None and now >= deadline:
            sys.exit("Home Screen not ready within 10 minutes")
        time.sleep(.04)


with tempfile.TemporaryDirectory() as tmp, socket.socket(socket.AF_UNIX) as link:
    address = tmp + "/panel"
    boot = clock()
    guest = sp.Popen([kernel, "--root", root, "--panel-socket", address, "--phone-display", "1080x2340@3", "--refresh", "90", "/sbin/launchd"],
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
