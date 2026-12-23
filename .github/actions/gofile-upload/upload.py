#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Upload one checked APK and its checked split archive to one Gofile folder."""

import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
from urllib.parse import urlsplit
import uuid
from zipfile import BadZipFile, ZipFile

URL = "https://upload.gofile.io/uploadfile"
PREFIX = "idroid_a17_prewarmed.tar.zst.part"


def fail(message):
    raise ValueError(message)


def checked_file(path):
    if path.is_symlink() or not path.is_file() or path.stat().st_size == 0:
        fail(f"Missing, empty or unsafe file: {path.name}")
    # curl's multipart syntax uses semicolons and quotes as delimiters.
    if any(c in str(path) for c in '\r\n;"'):
        fail("Unsafe file path")
    return path


def files_to_upload(apk, directory):
    checked_file(apk)
    try:
        with ZipFile(apk) as archive:
            if archive.testzip() is not None:
                fail("APK ZIP integrity check failed")
    except BadZipFile as exc:
        raise ValueError("APK is not a valid ZIP") from exc
    manifest = checked_file(directory / "SHA256SUMS.txt")
    if manifest.stat().st_size > 128 * 1024:
        fail("Checksum manifest is too large")
    text = manifest.read_text(encoding="ascii")
    entries = {}
    for line in text.splitlines():
        match = re.fullmatch(r"([a-fA-F0-9]{64}) [ *](" + re.escape(PREFIX) + r"[0-9]{3})", line)
        if not match or match.group(2) in entries:
            fail("Malformed or duplicate checksum entry")
        entries[match.group(2)] = match.group(1).lower()
    parts = sorted(directory.glob(PREFIX + "*"))
    if not parts or len(parts) != len(entries) or len(parts) > 1000:
        fail("Archive parts do not match the checksum manifest")
    for index, path in enumerate(parts):
        if path.name != f"{PREFIX}{index:03d}" or path.name not in entries:
            fail(f"Missing or unexpected archive part at index {index:03d}")
        checked_file(path)
        with path.open("rb") as stream:
            digest = hashlib.file_digest(stream, "sha256").hexdigest()
        if digest != entries[path.name]:
            fail(f"SHA-256 mismatch: {path.name}")
    return [apk, *parts, manifest]


def upload(files, token, summary):
    if not token or any(c in token for c in "\r\n"):
        fail("GOFILE_API_TOKEN is missing or invalid")
    with tempfile.TemporaryDirectory(prefix="gofile-") as temp:
        header = Path(temp) / "authorization"
        header.write_text("Authorization: Bearer " + token + "\n", encoding="utf-8")
        header.chmod(0o600)
        response = Path(temp) / "response.json"
        parent = None
        download_page = None
        for path in files:
            command = ["curl", "--silent", "--show-error", "--fail-with-body", "--proto", "=https",
                       "--connect-timeout", "30", "--max-time", "7200", "--header", "@" + str(header),
                       "--form", "file=@" + str(path), "--output", str(response), "--write-out", "%{http_code}"]
            if parent:
                command.extend(["--form-string", "folderId=" + parent])
            command.append(URL)
            # No retry: a dropped response can mean the upload succeeded. Do not
            # submit the same file again without a human checking the account.
            try:
                result = subprocess.run(command, capture_output=True, text=True, check=False)
            except OSError as exc:
                raise ValueError("Could not start curl") from exc
            if result.returncode or result.stdout != "200":
                status = result.stdout if re.fullmatch(r"[0-9]{3}", result.stdout) else "unknown"
                fail(f"Upload failed for {path.name} (HTTP {status}); inspect the existing folder before retrying")
            if response.stat().st_size > 1024 * 1024:
                fail("Gofile returned an oversized response")
            try:
                payload = json.loads(response.read_text(encoding="utf-8"))
                data = payload["data"]
                if payload["status"] != "ok" or data["name"] != path.name or data["size"] != path.stat().st_size:
                    fail(f"Gofile did not confirm {path.name}")
                folder = str(uuid.UUID(data["parentFolder"]))
                page = data["downloadPage"]
                parsed = urlsplit(page)
                if (parsed.scheme != "https" or parsed.netloc != "gofile.io" or parsed.query or parsed.fragment
                        or not re.fullmatch(r"/d/[a-zA-Z0-9_-]+", parsed.path)):
                    fail("Gofile returned an invalid folder link")
            except (KeyError, TypeError, ValueError, json.JSONDecodeError) as exc:
                raise ValueError(f"Invalid Gofile confirmation for {path.name}; check the account before retrying") from exc
            if parent and (folder != parent or page != download_page):
                fail("Gofile returned a different destination folder; inspect the account before retrying")
            parent, download_page = folder, page
            # Publish partial status too, so an operator can recover after a later failure.
            with summary.open("a", encoding="utf-8") as output:
                output.write(f"Gofile uploaded **{path.name}** to [{download_page}]({download_page}).\n\n")
            print(f"Uploaded {path.name}; link saved in the Actions summary.", flush=True)


def main():
    try:
        apk = Path(os.environ["IDROID_APK_PATH"])
        directory = Path(os.environ["IDROID_PARTS_DIR"])
        summary = Path(os.environ["GITHUB_STEP_SUMMARY"])
        upload(files_to_upload(apk, directory), os.environ.get("GOFILE_API_TOKEN", ""), summary)
    except (OSError, ValueError, KeyError) as exc:
        print(f"Gofile upload: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
