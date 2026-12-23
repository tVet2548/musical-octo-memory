# SPDX-License-Identifier: GPL-3.0-or-later
"""Recognize an iOS Home Screen icon and distinguish it from Settings controls."""

import csv
import io
from pathlib import Path
import tempfile
import os
import subprocess


def labels(image):
    # One OCR worker and a smaller image keep startup's iOS workload from
    # fighting Tesseract for all four CPUs in the memory-limited scope.
    reduced = image.convert("RGB").resize((image.width * 2 // 3, image.height * 2 // 3))
    scale = image.width / reduced.width
    try:
        with tempfile.TemporaryDirectory() as tmp:
            png = Path(tmp) / "frame.png"
            reduced.save(png)
            result = subprocess.run(
                ["tesseract", png, "stdout", "-l", "eng", "--psm", "11", "tsv"],
                capture_output=True, timeout=30, check=True,
                env=dict(os.environ, OMP_THREAD_LIMIT="1"),
            )
    except subprocess.TimeoutExpired:
        print("OCR scan timed out; waiting for another guest frame", flush=True)
        return {}
    words = {}
    for row in csv.DictReader(io.StringIO(result.stdout.decode()), delimiter="\t", quoting=csv.QUOTE_NONE):
        name = row.get("text", "").strip().lower().strip("-:,.")
        if name and float(row["conf"]) >= 55:
            left, top, width, height = [int(row[k]) for k in ("left", "top", "width", "height")]
            words.setdefault(name, []).append(((left + width / 2) * scale, (top + height / 2) * scale))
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
