#!/usr/bin/env python3
"""Google Play release helper for .github/workflows/android-play-release.yml.

  play_release.py validate                  check the dispatch inputs (env, see below)
  play_release.py upload --aab FILE ...     upload one AAB to a track as a completed release

validate reads VERSION_CODE, VERSION_NAME and RELEASE_NOTES from the environment (never from the
command line, so release notes can't break shell quoting) and exits 1 with a GitHub error line per
problem.

upload runs one Play Developer API edit: edits.insert -> edits.bundles.upload ->
edits.tracks.update (status completed, en-US release notes when given) -> edits.commit. The edit is
deleted again if any step fails, so nothing half-done is left behind. It reads the OAuth access
token from PLAY_ACCESS_TOKEN (google-github-actions/auth with the androidpublisher scope) and the
release notes from RELEASE_NOTES. Standard library only.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import sys
import urllib.error
import urllib.parse
import urllib.request
from typing import Callable

API = "https://androidpublisher.googleapis.com/androidpublisher/v3/applications"
UPLOAD_API = "https://androidpublisher.googleapis.com/upload/androidpublisher/v3/applications"

MAX_VERSION_CODE = 2_100_000_000
MAX_RELEASE_NOTES = 500
VERSION_NAME_RE = re.compile(r"(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)")
VERSION_CODE_RE = re.compile(r"[1-9][0-9]*")


def validate_inputs(version_code: str, version_name: str, release_notes: str) -> list[str]:
    """Problems with the dispatch inputs; empty when they are valid."""
    errors = []
    if not VERSION_CODE_RE.fullmatch(version_code):
        errors.append(f"version_code must be a positive integer without leading zeros, got {version_code!r}")
    elif int(version_code) > MAX_VERSION_CODE:
        errors.append(f"version_code must be <= {MAX_VERSION_CODE}, got {version_code}")
    if not VERSION_NAME_RE.fullmatch(version_name):
        errors.append(f"version_name must be MAJOR.MINOR.PATCH (e.g. 1.2.3), got {version_name!r}")
    if len(release_notes) > MAX_RELEASE_NOTES:
        errors.append(f"release_notes must be at most {MAX_RELEASE_NOTES} characters, got {len(release_notes)}")
    return errors


class PlayError(RuntimeError):
    pass


# A transport takes (method, url, body bytes or None, content type or None) and returns the parsed
# JSON response ({} for an empty body). It raises PlayError on an HTTP error.
Transport = Callable[[str, str, "bytes | None", "str | None"], dict]


def http_transport(token: str, timeout: float = 600) -> Transport:
    def send(method: str, url: str, body: bytes | None, content_type: str | None) -> dict:
        request = urllib.request.Request(url, data=body, method=method)
        request.add_header("Authorization", f"Bearer {token}")
        if content_type:
            request.add_header("Content-Type", content_type)
        try:
            with urllib.request.urlopen(request, timeout=timeout) as response:
                raw = response.read()
        except urllib.error.HTTPError as error:
            detail = error.read().decode("utf-8", "replace")[:2000]
            raise PlayError(f"{method} {url.split('?')[0]} -> HTTP {error.code}: {detail}") from None
        return json.loads(raw) if raw.strip() else {}

    return send


def release_body(track: str, version_code: int, version_name: str, release_notes: str) -> dict:
    release: dict = {
        "name": f"{version_name} ({version_code})",
        "versionCodes": [str(version_code)],
        "status": "completed",
    }
    if release_notes.strip():
        release["releaseNotes"] = [{"language": "en-US", "text": release_notes.strip()}]
    return {"track": track, "releases": [release]}


def upload_release(
    send: Transport,
    package: str,
    aab: bytes,
    track: str,
    version_code: int,
    version_name: str,
    release_notes: str,
    log: Callable[[str], None] = print,
) -> dict:
    """Run one edit that uploads `aab` and releases it on `track`. Returns the committed edit."""
    app = f"{API}/{urllib.parse.quote(package)}"
    edit = send("POST", f"{app}/edits", b"{}", "application/json")
    edit_id = edit.get("id")
    if not edit_id:
        raise PlayError(f"edits.insert returned no edit id: {edit}")
    edit_path = f"{app}/edits/{urllib.parse.quote(edit_id)}"
    log(f"Opened edit {edit_id} for {package}")
    try:
        bundle = send(
            "POST",
            f"{UPLOAD_API}/{urllib.parse.quote(package)}/edits/{urllib.parse.quote(edit_id)}/bundles?uploadType=media",
            aab,
            "application/octet-stream",
        )
        uploaded = int(bundle.get("versionCode", -1))
        if uploaded != version_code:
            raise PlayError(f"Play read versionCode {uploaded} from the bundle, expected {version_code}")
        log(f"Uploaded bundle versionCode {uploaded} (sha256 {bundle.get('sha256', '?')})")
        body = release_body(track, version_code, version_name, release_notes)
        send("PUT", f"{edit_path}/tracks/{urllib.parse.quote(track)}", json.dumps(body).encode(), "application/json")
        log(f"Set {track} track to a completed release of {version_code}")
        committed = send("POST", f"{edit_path}:commit", None, None)
        log(f"Committed edit {committed.get('id', edit_id)}")
        return committed
    except BaseException:
        try:
            send("DELETE", edit_path, None, None)
            log(f"Deleted edit {edit_id} after the failure")
        except PlayError as cleanup_error:
            log(f"Could not delete edit {edit_id}: {cleanup_error}")
        raise


def cmd_validate(_: argparse.Namespace) -> int:
    errors = validate_inputs(
        os.environ.get("VERSION_CODE", ""),
        os.environ.get("VERSION_NAME", ""),
        os.environ.get("RELEASE_NOTES", ""),
    )
    for error in errors:
        print(f"::error::{error}")
    return 1 if errors else 0


def cmd_upload(args: argparse.Namespace) -> int:
    token = os.environ.get("PLAY_ACCESS_TOKEN", "")
    if not token:
        print("::error::PLAY_ACCESS_TOKEN is not set")
        return 1
    notes = os.environ.get("RELEASE_NOTES", "")
    errors = validate_inputs(str(args.version_code), args.version_name, notes)
    for error in errors:
        print(f"::error::{error}")
    if errors:
        return 1
    with open(args.aab, "rb") as handle:
        aab = handle.read()
    try:
        upload_release(
            http_transport(token),
            args.package,
            aab,
            args.track,
            args.version_code,
            args.version_name,
            notes,
        )
    except PlayError as error:
        print(f"::error::{error}")
        return 1
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)
    sub.add_parser("validate", help="validate VERSION_CODE, VERSION_NAME and RELEASE_NOTES").set_defaults(run=cmd_validate)
    upload = sub.add_parser("upload", help="upload an AAB and release it on a track")
    upload.add_argument("--package", required=True)
    upload.add_argument("--aab", required=True)
    upload.add_argument("--track", default="internal")
    upload.add_argument("--version-code", type=int, required=True)
    upload.add_argument("--version-name", required=True)
    upload.set_defaults(run=cmd_upload)
    args = parser.parse_args(argv)
    return args.run(args)


if __name__ == "__main__":
    sys.exit(main())
