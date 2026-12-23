#!/usr/bin/python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Synthetic ikernel peer for testing the Linux viewer without firmware."""

import ctypes
from pathlib import Path
import socket
import struct
import sys
import time

import panel


def frame(channel):
    header = struct.pack("<4I", panel.FRAME, 32, 32, channel)
    return header + bytes([channel, 0, 0, 255]) * 1024


assert Path("build/rootfs/sbin/launchd").stat().st_size == 0
print("Synthetic panel test only; no guest running", flush=True)
with socket.socket(socket.AF_UNIX) as listener:
    listener.bind(sys.argv[sys.argv.index("--panel-socket") + 1])
    listener.listen()
    with listener.accept()[0] as conn:
        ctypes.CDLL(None).prctl(15, b"SpringBoard", 0, 0, 0)
        conn.sendall(frame(128))
        for phase in range(3):
            event = struct.unpack("<3I2f", panel.recv_exact(conn, 20))
            assert event[:3] == (panel.TOUCH, 0, phase)
        conn.sendall(frame(255))
        time.sleep(30)
