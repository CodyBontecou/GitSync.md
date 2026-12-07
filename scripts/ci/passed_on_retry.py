#!/usr/bin/env python3
"""List tests that failed and then passed on CI's single automatic retry.

CI retries a failing test once (xcodebuild -retry-tests-on-failure, Gradle
org.gradle.test-retry). A test that only passed on that retry is flaky: the
job stays green, so this report is the place it shows up.

Usage:
  passed_on_retry.py xcodebuild <xcodebuild-output.txt>
  passed_on_retry.py junit <dir-or-xml> [<dir-or-xml> ...]

Prints a Markdown section (nothing if no test passed only on retry) and, when
GITHUB_STEP_SUMMARY is set, appends it to the job summary. Always exits 0: it
reports, it never decides the build result.
"""

from __future__ import annotations

import os
import re
import sys
import xml.etree.ElementTree as ET
from pathlib import Path

# XCTest:        Test Case '-[SyncMDTests.Foo testBar]' failed (1.123 seconds).
# Swift Testing: ✘ Test bar() failed after 0.010 seconds ...   ✔ Test bar() passed after ...
XCTEST_RESULT = re.compile(r"Test Case '-\[(?P<name>[^\]]+)\]' (?P<result>passed|failed)")
SWIFT_TESTING_RESULT = re.compile(r"^[✔✘] Test (?P<name>.+?) (?P<result>passed|failed) after")


def xcodebuild_flaky(log: Path) -> list[str]:
    failed: set[str] = set()
    passed_after_failure: list[str] = []
    with log.open(encoding="utf-8", errors="replace") as handle:
        for line in handle:
            match = XCTEST_RESULT.search(line) or SWIFT_TESTING_RESULT.search(line.strip())
            if not match:
                continue
            name, result = match["name"], match["result"]
            if result == "failed":
                failed.add(name)
            elif name in failed and name not in passed_after_failure:
                passed_after_failure.append(name)
    return passed_after_failure


def junit_files(paths: list[str]) -> list[Path]:
    files: list[Path] = []
    for raw in paths:
        path = Path(raw)
        if path.is_dir():
            files.extend(sorted(path.rglob("TEST-*.xml")))
        elif path.is_file():
            files.append(path)
    return files


def junit_flaky(paths: list[str]) -> list[str]:
    outcomes: dict[str, set[str]] = {}
    order: list[str] = []
    for file in junit_files(paths):
        try:
            root = ET.parse(file).getroot()
        except ET.ParseError:
            continue
        for case in root.iter("testcase"):
            name = f"{case.get('classname', '')}.{case.get('name', '')}"
            if case.find("skipped") is not None:
                continue
            failed = case.find("failure") is not None or case.find("error") is not None
            if name not in outcomes:
                outcomes[name] = set()
                order.append(name)
            outcomes[name].add("failed" if failed else "passed")
    return [name for name in order if outcomes[name] == {"failed", "passed"}]


def main(argv: list[str]) -> int:
    if len(argv) < 3 or argv[1] not in {"xcodebuild", "junit"}:
        print(__doc__, file=sys.stderr)
        return 0
    if argv[1] == "xcodebuild":
        log = Path(argv[2])
        flaky = xcodebuild_flaky(log) if log.is_file() else []
    else:
        flaky = junit_flaky(argv[2:])
    if not flaky:
        print("No test needed the retry.")
        return 0
    lines = [
        "### Tests that passed only on retry",
        "",
        "These failed once and passed on CI's automatic retry. The job passed, but each one is flaky: fix it or file an issue.",
        "",
        *[f"- `{name}`" for name in flaky],
        "",
    ]
    report = "\n".join(lines)
    print(report)
    for name in flaky:
        print(f"::warning title=Flaky test::{name} failed, then passed on retry")
    summary = os.environ.get("GITHUB_STEP_SUMMARY")
    if summary:
        with open(summary, "a", encoding="utf-8") as handle:
            handle.write(report + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
