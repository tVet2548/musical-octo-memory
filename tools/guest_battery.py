# SPDX-License-Identifier: GPL-3.0-or-later
"""Test-only battery report for upstream ikernel's documented IDBT link."""

import struct


def full_report():
    # IDBT, percent, Android status (full), plugged (AC), present, temperature
    # (tenths of a degree C), voltage (mV), current (mA), charge and cycles.
    return struct.pack("<4s9i", b"IDBT", 100, 5, 1, 1, 250, 4200, 0, -1, -1)


def control_center_status(image):
    # The percentage sits below Control Center's edit and power buttons.
    w, h = image.size
    return image.crop((round(w * .53), round(h * .101), round(w * .82), round(h * .143)))


def shows_full_charge(words):
    # Only examine the Control Center status area, never e.g. a widget's text.
    if any(y < 240 for _, y in words.get("100%", ())):
        return True
    digits = words.get("100", ())
    percent = words.get("%", ())
    return any(y < 240 and abs(y - py) < 28 and 0 < px - x < 90
               for x, y in digits for px, py in percent)
