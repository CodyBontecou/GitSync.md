"""Tests for scripts/play_release.py (no network: a fake transport records the Play API calls)."""

import json
import os
import sys
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

import play_release  # noqa: E402
from play_release import PlayError, release_body, upload_release, validate_inputs  # noqa: E402


class FakePlay:
    def __init__(self, bundle_version_code=42, fail_on=None):
        self.calls = []
        self.bundle_version_code = bundle_version_code
        self.fail_on = fail_on

    def __call__(self, method, url, body, content_type):
        path = url.split("/v3/applications/", 1)[1]
        self.calls.append((method, path, body, content_type))
        if self.fail_on and self.fail_on in path and method != "DELETE":
            raise PlayError(f"{method} {path} -> HTTP 500")
        if method == "POST" and path.endswith("/edits"):
            return {"id": "edit-1"}
        if "/bundles" in path:
            return {"versionCode": self.bundle_version_code, "sha256": "abc"}
        if path.endswith(":commit"):
            return {"id": "edit-1"}
        return {}


class ValidateInputsTest(unittest.TestCase):
    def test_accepts_valid_inputs(self):
        self.assertEqual(validate_inputs("42", "1.2.3", ""), [])
        self.assertEqual(validate_inputs("2100000000", "10.0.0", "x" * 500), [])

    def test_rejects_bad_version_codes(self):
        for code in ["", "0", "-1", "012", "1.5", "abc", "2100000001", " 4"]:
            with self.subTest(code=code):
                self.assertEqual(len(validate_inputs(code, "1.2.3", "")), 1)

    def test_rejects_bad_version_names(self):
        for name in ["", "1.2", "1.2.3.4", "v1.2.3", "1.2.3-beta", "01.2.3", "1.2.x", "1.2.3\n"]:
            with self.subTest(name=name):
                self.assertEqual(len(validate_inputs("42", name, "")), 1)

    def test_rejects_long_release_notes(self):
        errors = validate_inputs("42", "1.2.3", "é" * 501)
        self.assertEqual(len(errors), 1)
        self.assertIn("500", errors[0])

    def test_validate_command_reads_environment(self):
        env = {"VERSION_CODE": "7", "VERSION_NAME": "1.2.3", "RELEASE_NOTES": "Fixes"}
        with mock.patch.dict(os.environ, env, clear=False):
            self.assertEqual(play_release.main(["validate"]), 0)
        env["VERSION_NAME"] = "1.2"
        with mock.patch.dict(os.environ, env, clear=False), mock.patch("builtins.print"):
            self.assertEqual(play_release.main(["validate"]), 1)


class ReleaseBodyTest(unittest.TestCase):
    def test_completed_release_with_notes(self):
        body = release_body("internal", 42, "1.2.3", "  Faster sync.\n")
        self.assertEqual(
            body,
            {
                "track": "internal",
                "releases": [
                    {
                        "name": "1.2.3 (42)",
                        "versionCodes": ["42"],
                        "status": "completed",
                        "releaseNotes": [{"language": "en-US", "text": "Faster sync."}],
                    }
                ],
            },
        )

    def test_no_notes_when_empty(self):
        body = release_body("internal", 42, "1.2.3", "  ")
        self.assertNotIn("releaseNotes", body["releases"][0])


class UploadReleaseTest(unittest.TestCase):
    def run_upload(self, fake, notes="Notes"):
        return upload_release(fake, "com.bontecou.syncmd", b"AAB", "internal", 42, "1.2.3", notes, log=lambda _: None)

    def test_runs_the_edit_in_order(self):
        fake = FakePlay()
        self.run_upload(fake)
        self.assertEqual(
            [(method, path) for method, path, _, _ in fake.calls],
            [
                ("POST", "com.bontecou.syncmd/edits"),
                ("POST", "com.bontecou.syncmd/edits/edit-1/bundles?uploadType=media"),
                ("PUT", "com.bontecou.syncmd/edits/edit-1/tracks/internal"),
                ("POST", "com.bontecou.syncmd/edits/edit-1:commit"),
            ],
        )
        self.assertEqual(fake.calls[1][2:], (b"AAB", "application/octet-stream"))
        track = json.loads(fake.calls[2][2])
        self.assertEqual(track["releases"][0]["status"], "completed")
        self.assertEqual(track["releases"][0]["releaseNotes"][0]["text"], "Notes")

    def test_version_code_mismatch_deletes_the_edit(self):
        fake = FakePlay(bundle_version_code=41)
        with self.assertRaisesRegex(PlayError, "expected 42"):
            self.run_upload(fake)
        self.assertEqual(fake.calls[-1][:2], ("DELETE", "com.bontecou.syncmd/edits/edit-1"))
        self.assertFalse(any(path.endswith(":commit") for _, path, _, _ in fake.calls))

    def test_track_failure_deletes_the_edit(self):
        fake = FakePlay(fail_on="/tracks/")
        with self.assertRaises(PlayError):
            self.run_upload(fake)
        self.assertEqual(fake.calls[-1][0], "DELETE")

    def test_upload_command_needs_a_token(self):
        with mock.patch.dict(os.environ, {"PLAY_ACCESS_TOKEN": ""}), mock.patch("builtins.print") as printed:
            code = play_release.main(
                ["upload", "--package", "p", "--aab", "/nonexistent", "--version-code", "1", "--version-name", "1.0.0"]
            )
        self.assertEqual(code, 1)
        self.assertIn("PLAY_ACCESS_TOKEN", printed.call_args[0][0])


if __name__ == "__main__":
    unittest.main()
