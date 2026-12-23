# SPDX-License-Identifier: GPL-3.0-or-later
"""Recognize an iOS Home Screen icon and distinguish it from Settings controls."""

import csv
import io
import subprocess


def labels(image):
    png = io.BytesIO()
    image.save(png, format="PNG")
    result = subprocess.run(
        ["tesseract", "stdin", "stdout", "-l", "eng", "--psm", "11", "tsv"],
        input=png.getvalue(), capture_output=True, timeout=12, check=True,
    )
    words = {}
    for row in csv.DictReader(io.StringIO(result.stdout.decode()), delimiter="\t"):
        name = row.get("text", "").strip().lower().strip("-:,.")
        if name and float(row["conf"]) >= 55:
            left, top, width, height = [int(row[k]) for k in ("left", "top", "width", "height")]
            words.setdefault(name, []).append((left + width / 2, top + height / 2))
    return words


def home_settings(words):
    # The Settings icon label is on the first Home Screen, below the widget row.
    if len({"calendar", "photos", "camera", "clock", "wallet", "mail"} & words.keys()) < 3:
        return None
    for x, y in words.get("settings", []):
        if 90 < x < 1010 and 900 < y < 2000:
            return x, y - 76
    return None


def settings_open(words):
    # A Home Screen app label or icons loading cannot reveal these controls.
    return (any(y < 470 for _, y in words.get("settings", []))
            and len({"airplane", "bluetooth", "cellular", "battery", "general", "notifications", "wi-fi"}
                    & words.keys()) >= 3)
