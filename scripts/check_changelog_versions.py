#!/usr/bin/env python3
"""Check that each app's bundled changelog has release notes for the app's current version.

  check_changelog_versions.py [--root DIR]

The What's New sheet shows a changelog version only once a build reporting that version runs, so
notes for the next release go straight under `## [X.Y.Z]` (date optional) and there is no
`## [Unreleased]` section. This check fails when:

- the changelog has no entry for the app's current version, or
- the changelog still has an `## [Unreleased]` heading.

Apps checked (the ones that bundle and show a changelog):
- iOS (iPhone and iPad): Sync.md/CHANGELOG.md vs MARKETING_VERSION of the bontecou.Sync-md target.
- Android: android/CHANGELOG.android.md vs versionName in android/app/build.gradle.kts.

No dependencies; runs in CI (.github/workflows/build-number-guard.yml) and locally in seconds.
"""

from __future__ import annotations

import argparse
import os
import re
import sys
from pathlib import Path
from typing import NamedTuple

IOS_CHANGELOG = "Sync.md/CHANGELOG.md"
IOS_PBXPROJ = "Sync.md.xcodeproj/project.pbxproj"
IOS_BUNDLE_ID = "bontecou.Sync-md"
ANDROID_CHANGELOG = "android/CHANGELOG.android.md"
ANDROID_GRADLE = "android/app/build.gradle.kts"


class App(NamedTuple):
    name: str
    changelog: str
    version_source: str


def heading_version(heading: str) -> str | None:
    """Version from a `## ` heading, mirroring ChangelogParser.parseVersionHeading (iOS/Android).

    `[3.0.4] - 2026-11-30`, `3.0.4 - 2026-11-30`, `[3.0.4]`, `[3.0.4](link)` or `v3.0.4`.
    None for `[Unreleased]` and any other heading that isn't a version.
    """
    rest = heading.strip()
    if rest.startswith("["):
        close = rest.find("]")
        if close < 0:
            return None
        version = rest[1:close]
    else:
        version = rest.split(" ", 1)[0]
    version = version.strip()
    if version[:1].lower() == "v":
        version = version[1:]
    return version if version[:1].isdigit() else None


def version_key(version: str) -> tuple[int, ...]:
    """Numeric components, as ChangelogVersionOrder compares them: "3.0" == "3.0.0"."""
    parts = []
    for part in version.split("."):
        digits = re.match(r"\d*", part).group(0)
        parts.append(int(digits) if digits else 0)
    while len(parts) > 1 and parts[-1] == 0:
        parts.pop()
    return tuple(parts)


def changelog_headings(text: str) -> list[str]:
    return [m.group(1) for m in re.finditer(r"^##(?!#)\s+(.*?)\s*$", text, re.MULTILINE)]


def ios_versions(pbxproj: str) -> list[str]:
    """MARKETING_VERSION of every build configuration of the app target (not the widget or tests)."""
    versions = []
    for block in re.findall(r"buildSettings = \{(.*?)\n\s*\};", pbxproj, re.DOTALL):
        bundle = re.search(r'"?PRODUCT_BUNDLE_IDENTIFIER"?\s*=\s*"?([^";]+)"?;', block)
        version = re.search(r'"?MARKETING_VERSION"?\s*=\s*"?([^";]+)"?;', block)
        if bundle and version and bundle.group(1).strip() == IOS_BUNDLE_ID:
            versions.append(version.group(1).strip())
    return versions


def android_versions(gradle: str) -> list[str]:
    return re.findall(r'^\s*versionName\s*=\s*"([^"]+)"', gradle, re.MULTILINE)


def check_app(app: App, versions: list[str], changelog_text: str) -> list[str]:
    errors = []
    if not versions:
        return [f"{app.name}: no app version found in {app.version_source}"]
    distinct = sorted(set(versions))
    if len(distinct) > 1:
        errors.append(
            f"{app.name}: {app.version_source} has different versions ({', '.join(distinct)}); "
            "make them match"
        )
    headings = changelog_headings(changelog_text)
    if any(re.match(r"\[?\s*unreleased\b", h, re.IGNORECASE) for h in headings):
        errors.append(
            f"{app.changelog} has an `## [Unreleased]` heading. Move its notes under the version they "
            "ship in, `## [X.Y.Z]` (date optional), and delete the heading. The app hides a version "
            "until a build reporting it runs, so notes can be written ahead of a release."
        )
    listed = {version_key(v) for v in (heading_version(h) for h in headings) if v}
    for version in distinct:
        if version_key(version) not in listed:
            errors.append(
                f"{app.changelog} has no `## [{version}]` entry; add release notes for {version} "
                f"(date optional). The app version comes from {app.version_source}."
            )
    return errors


def run(root: Path) -> list[str]:
    errors = []
    ios = App("iOS", IOS_CHANGELOG, f"{IOS_PBXPROJ} (MARKETING_VERSION, {IOS_BUNDLE_ID})")
    android = App("Android", ANDROID_CHANGELOG, f"{ANDROID_GRADLE} (versionName)")
    for app, source, extract in (
        (ios, IOS_PBXPROJ, ios_versions),
        (android, ANDROID_GRADLE, android_versions),
    ):
        changelog_path, source_path = root / app.changelog, root / source
        missing = [str(p.relative_to(root)) for p in (changelog_path, source_path) if not p.is_file()]
        if missing:
            errors.append(f"{app.name}: missing {', '.join(missing)}")
            continue
        errors += check_app(
            app,
            extract(source_path.read_text(encoding="utf-8")),
            changelog_path.read_text(encoding="utf-8"),
        )
    return errors


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--root", type=Path, default=Path(__file__).resolve().parent.parent)
    args = parser.parse_args(argv)
    errors = run(args.root)
    for error in errors:
        print(f"::error::{error}" if _in_github_actions() else f"error: {error}")
    if not errors:
        print("Changelogs have entries for the current iOS and Android versions.")
    return 1 if errors else 0


def _in_github_actions() -> bool:
    return os.environ.get("GITHUB_ACTIONS") == "true"


if __name__ == "__main__":
    sys.exit(main())
