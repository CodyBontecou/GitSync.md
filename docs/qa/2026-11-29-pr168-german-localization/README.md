---
status: merged
covers: [pr#168]
tested: fa678215df92f7ebb0594b45611d27035a09b397
updated: 2026-11-29
---

# German localization on device: Background Sync screens (PR #168)

PR #168 merged to main as `e6c0d67b040259a106ceea1090f94b26a199f8a1` on 2026-11-29. It includes the maintainer follow-up `1ce62708`, which uses "Hintergrund-Sync" as the German name of Background Sync and German quotes in `Die Git-Referenz „%@“ zeigt auf keinen Commit.`

This QA checks that the merged German strings show correctly on an iPhone. It walks the screens where "Hintergrund-Sync" appears and looks for truncated, overlapping or leftover English text. It was run after the merge on main `fa678215`, which contains `e6c0d67b`.

## Setup

- Debug build of `fa678215` on the iPhone 18 Pro simulator (pool device), built with `xcodebuild build -project Sync.md.xcodeproj -scheme Sync.md -configuration Debug -derivedDataPath build/DerivedData`.
- Launch arguments: `-AppleLanguages (de) -AppleLocale de_DE`, the local `-UITestGitToolsFixture behind` repo (no network, no account) and Background Sync off.

## Results

| Check | Command | Result |
| --- | --- | --- |
| E2E, German Background Sync screens | `argent e2e run pr168-german-background-sync --platform ios --device <udid>` | PASS 27/27, twice in a row, no warnings (`e2e-run.txt`) |
| Same test on the #185 build | same command | PASS 27/27, twice in a row, after moving one check (below) |

The test (`.argent/e2e/pr168-german-background-sync.yaml`) goes from home to App-Einstellungen, opens the Hintergrund-Sync row (off), turns it on through the opt-in sheet and scrolls the on-state screen. It checks these texts:

- Settings row: "Hintergrund-Sync" with the value "aus".
- Off state and opt-in sheet: the "Hintergrund-Sync einschalten" buttons.
- On state: the two-line header `Hintergrund-` / `Sync`, the "Hintergrund-Sync aktivieren" toggle, the fine print quoting „Hintergrund-Sync aktivieren“, "Status von Hintergrund-Sync", "In Hintergrund-Sync einbezogen" and "Daten & Datenschutz".

Coordinate exceptions: the settings gear, the settings row and the two turn-on buttons are tapped by position, and the sheet and screen are scrolled with raw swipes. The runner's view tree doesn't contain these SwiftUI elements, so the checks stay raw `await-ui-element` steps, as in `issue111-automatic-sync-crash-pause.yaml`. Each tap or swipe is followed by a check that proves where it landed.

Test repair: one later replay failed because the "In Hintergrund-Sync einbezogen" row sat just below the screen after a scroll stopped short. That check now runs after the last scroll, where the row is always on screen.

## Findings

No German text is truncated or overlaps on these screens, and no "Background Sync" is left in German. Both lines of the `Hintergrund-` / `Sync` header fit at 34 pt.

Smaller points, none blocking:

- Fixed in #185: the toggle subtitle said "Repositories" while the rest of the app says "Repositorys" (8 strings in all), and the Push Sync card title said "Push Sync" while the data section says "Push-Sync optional" (now "Push-Sync" everywhere). #185 also uses the shortcut's real German name „Alle Repositorys pullen“ in two strings that misnamed it.
- "Wo synchronisiert wird" wraps onto two lines in the data section. It's readable, just not on one line like the other rows.
- On the iPhone 18 Pro, the opt-in sheet's "Hintergrund-Sync einschalten" button starts half below the bottom edge and needs a short scroll. The English layout wasn't compared.

## Screenshots (iPhone 18 Pro simulator, German, debug build)

| | |
| --- | --- |
| ![Home](images/01-home.png) | ![Settings](images/02-settings.png) |
| ![Background Sync off](images/03-background-sync-off.png) | ![Opt-in sheet](images/04-opt-in-sheet.png) |
| ![Background Sync on](images/05-background-sync-on.png) | ![Fine print](images/06-fine-print.png) |
| ![Status](images/07-status.png) | ![Data and privacy](images/08-data.png) |
