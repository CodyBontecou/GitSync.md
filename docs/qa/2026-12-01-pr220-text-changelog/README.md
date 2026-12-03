---
status: merged
covers: [pr#220]
tested: f4c66b1a8aadd5a72300e91a7d7f7a48105d043b
updated: 2026-12-02
---

# Plain-text changelog sheet (iOS + Android)

Merged to main on 2026-12-02 as 004e9a392 (#220, including the stacked #228).

QA for the pi-style What's New / changelog sheet that replaces Notelet on iOS and the old WhatsNewDialog / ReleaseNotesScreen on Android.

## Device runs (Argent e2e, replayed with the CLI)

| Test | Device | Result |
| --- | --- | --- |
| `.argent/e2e/whats-new-changelog-device.yaml` | iPhone 13 Pro Max (physical, iOS) | 61/61 |
| `.argent/e2e/whats-new-changelog-android.yaml` | Pixel 7 (physical, Android) | 60/60 |
| `.argent/e2e/whats-new-changelog.yaml` | iPhone 18 Pro pool simulator | 73/73, twice (first pass, before the fix pass) |

Commands: `argent e2e run <name> --platform <ios|android> --device <id> --output <scratch>`. The device tests use id selectors only. The simulator test uses commented coordinate taps because Argent's simulator tree can't see ids inside the sheet. The device copy exists because a missed coordinate tap on the home screen could hit a real repo row or sync control.

Unit tests: iOS `ChangelogParserTests` 10/10; Kotlin `:core:test --tests 'com.bontecou.syncmd.changelog.*'` 11/11.

## What was covered

Sheet after an update (only unseen versions, never newer than the running app), version collapse/expand, Full changelog (header switches to "GitSync.md / Changelog", button "Done"), per-item video toggle, the Media switch overriding it both ways, Continue, light and dark, and Settings › What's new opening the full history.

## Screenshots

`screenshots/<device>-gitsync-<light|dark>-<a|b|c>.png`, downscaled: (a) launch sheet, (b) video expanded, (c) full history. No real repositories or user data are visible.

## Side effects

Debug builds installed over the existing debug apps; nothing uninstalled or cleared. The tests rewrite the debug app's notes-seen and Media-switch preferences only.
