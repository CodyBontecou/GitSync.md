import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "ci"))

import passed_on_retry  # noqa: E402


class XcodebuildTests(unittest.TestCase):
    def test_lists_tests_that_failed_then_passed(self):
        log = "\n".join(
            [
                "Test Case '-[SyncMDTests.A testStable]' passed (0.010 seconds).",
                "Test Case '-[SyncMDTests.A testFlaky]' failed (1.123 seconds).",
                "Test Case '-[SyncMDTests.A testBroken]' failed (0.2 seconds).",
                "Test Case '-[SyncMDTests.A testFlaky]' passed (0.900 seconds).",
                "Test Case '-[SyncMDTests.A testBroken]' failed (0.2 seconds).",
                "✘ Test swiftFlaky() failed after 0.010 seconds with 1 issue.",
                "✔ Test swiftFlaky() passed after 0.011 seconds.",
            ]
        )
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "xcodebuild.txt"
            path.write_text(log, encoding="utf-8")
            self.assertEqual(
                passed_on_retry.xcodebuild_flaky(path),
                ["SyncMDTests.A testFlaky", "swiftFlaky()"],
            )


class JUnitTests(unittest.TestCase):
    def test_lists_cases_with_a_failed_and_a_passed_execution(self):
        xml = """<?xml version="1.0"?>
<testsuite name="com.example.FooTest">
  <testcase classname="com.example.FooTest" name="stable"/>
  <testcase classname="com.example.FooTest" name="flaky"><failure message="boom"/></testcase>
  <testcase classname="com.example.FooTest" name="flaky"/>
  <testcase classname="com.example.FooTest" name="broken"><failure message="boom"/></testcase>
  <testcase classname="com.example.FooTest" name="broken"><failure message="boom"/></testcase>
  <testcase classname="com.example.FooTest" name="ignored"><skipped/></testcase>
</testsuite>
"""
        with tempfile.TemporaryDirectory() as tmp:
            results = Path(tmp) / "test-results" / "test"
            results.mkdir(parents=True)
            (results / "TEST-com.example.FooTest.xml").write_text(xml, encoding="utf-8")
            self.assertEqual(passed_on_retry.junit_flaky([tmp]), ["com.example.FooTest.flaky"])


if __name__ == "__main__":
    unittest.main()
