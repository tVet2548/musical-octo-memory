#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Boot the prepared iPhone guest and mirror ikernel's CPU panel to X11.
set -euo pipefail
cd "$(dirname "$0")/.."
root=${IDROID_SMOKE_ROOT:-build/rootfs}
artifacts=${IDROID_SMOKE_ARTIFACTS:-build/artifacts}
mkdir -p "$artifacts/screenshots"
rm -f "$artifacts"/screenshots/{frame_*,touch-*,battery-*}.png
exec > >(tee "$artifacts/fps_boot.log") 2>&1

[[ $(uname -m) == aarch64 ]] || { echo "Native ARM64 Linux required"; exit 1; }
[[ -x build/ikernel && ${IKERNEL:-build/ikernel} -ef build/ikernel ]] ||
    { echo "Expected the Linux ikernel built by CMake"; exit 1; }
for path in .system-volume private/var/.data-volume sbin/launchd \
    System/Library/CoreServices/SpringBoard.app/SpringBoard; do
    [[ -f $root/$path ]] || { echo "Missing guest file: $path"; exit 1; }
done
sha256sum build/ikernel "$root/sbin/launchd"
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
    sudo -u "$(id -un)" env IDROID_SMOKE_BATTERY_100="${IDROID_SMOKE_BATTERY_100:-0}" \
    IDROID_SMOKE_ROOT="$root" IDROID_SMOKE_ARTIFACTS="$artifacts" \
    PYTHONPATH="$PWD/sandbox/iDroid/tools:$PWD/tools" \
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
from guest_battery import control_center_status, full_report, shows_full_charge
import panel

kernel = Path("build/ikernel").resolve()
root = Path(os.environ["IDROID_SMOKE_ROOT"]).resolve()
screens = Path(os.environ["IDROID_SMOKE_ARTIFACTS"]) / "screenshots"
icons = root / "private/var/mobile/Library/SpringBoard/IconState.plist"
scope = Path("/sys/fs/cgroup") / Path("/proc/self/cgroup").read_text().strip().split("::")[1].lstrip("/")
clock = time.monotonic
battery_test = os.environ["IDROID_SMOKE_BATTERY_100"] == "1"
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


def connect(link, address, deadline):
    while True:
        healthy()
        try:
            link.connect(address)
            return
        except (FileNotFoundError, ConnectionRefusedError):
            if clock() >= deadline:
                sys.exit(f"Timed out connecting to {Path(address).name}")
            time.sleep(.02)


def open_control_center():
    x, start, finish = .94, .004, .40
    panel.touch(link, 0, x, start)
    for step in range(1, 13):
        time.sleep(.02)
        panel.touch(link, 1, x, start + (finish - start) * step / 12)
    panel.touch(link, 2, x, finish)


def verify_battery(frames, before):
    open_control_center()
    deadline = clock() + 35
    last_seq = before
    while clock() < deadline:
        healthy()
        with frames.cond:
            current = frames.last
        if current and current[2] != last_seq:
            w, h, last_seq, rgba = current
            image = Image.frombytes("RGBA", (w, h), rgba).convert("RGB")
            status = control_center_status(image)
            image.save(screens / "battery-control-center.png")
            if shows_full_charge(labels(status)):
                print(f"Battery PASS: iOS Control Center reports 100%, seq={last_seq}")
                return
        time.sleep(.15)
    sys.exit("iOS Control Center did not report 100% battery")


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
                        frame.save(screens / "touch-readiness.png")
                        target = home_settings(labels(frame))
                        if target:
                            ready = now
                            print(f"Home Screen PID={pid}, native panel={w}x{h}, seq={seq} at +{now-boot:.1f}s")
                elif clicked_at is not None and seq != clicked_seq:
                    if settings_open(labels(frame)):
                        if springboard() != pid:
                            sys.exit("SpringBoard restarted during touch verification")
                        frame.save(screens / "touch-settings.png")
                        print(f"Touch PASS: Settings controls appeared after tapping its Home Screen icon, seq={seq}")
                        if battery_test:
                            verify_battery(frames, seq)
                        return
                print(f"Boot +{now-boot:.1f}s: frames={shown}, ready={ready is not None}, tapped={clicked_at is not None}")

            if ready is not None and index < 5 and now >= ready + 3 + 4 * index:
                if springboard() != pid or not content(frame):
                    sys.exit("SpringBoard restarted or stopped drawing")
                index += 1
                name = screens / f"frame_{index:02}.png"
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
                frame.save(screens / "touch-home.png")
                x, y = target
                clicked_at, clicked_seq = clock(), seq
                panel.touch(link, 0, x / w, y / h)
                time.sleep(.12)
                panel.touch(link, 2, x / w, y / h)
                print(f"Tapped Settings at ({x:.0f}, {y:.0f}) on guest panel seq={seq}")

        if clicked_at is not None and now >= clicked_at + 90:
            frame.save(screens / "touch-timeout.png")
            sys.exit("Settings controls did not appear after the touch")
        if ready is None and now >= deadline:
            sys.exit("Home Screen not ready within 10 minutes")
        time.sleep(.04)


with tempfile.TemporaryDirectory() as tmp, socket.socket(socket.AF_UNIX) as link:
    address = tmp + "/panel"
    battery_address = tmp + "/battery"
    args = [kernel, "--root", root, "--panel-socket", address,
            "--phone-display", "1080x2340@3", "--refresh", "90"]
    if battery_test:
        args += ["--battery-socket", battery_address]
    boot = clock()
    guest = sp.Popen([*args, "/sbin/launchd"], start_new_session=True, stdin=sp.DEVNULL)
    try:
        if battery_test:
            # Supply the report before launchd finishes its first battery probe.
            with socket.socket(socket.AF_UNIX) as battery:
                connect(battery, battery_address, boot + 10)
                battery.sendall(full_report())
            print("Sent test-only 100% report over ikernel's IDBT socket")
        connect(link, address, boot + 120)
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
sync -f "$root"
