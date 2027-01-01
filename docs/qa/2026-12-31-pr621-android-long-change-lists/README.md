---
status: merged
covers: [pr#621]
tested: ca14e3bebace3e27c6c717b598f4e10e61d64f4f
updated: 2026-12-31
---

# Android: long changed-file lists

PR #621 merged as 0084b1af659a6d22c3c54d3828985706f9e33dac.

A vault with thousands of changes built every row at once and could run out of memory.

Pixel 7, Android 17, debug build under a separate app ID, 6,000 generated notes with 2,949 edited. The QA build also contained PR #620. The build tested on the phone has the same app code as the tested commit; only the new device test was adjusted afterwards.

## Memory in use with the list open (Dalvik heap allocated)

| Build | Run 1 | Run 2 | Run 3 |
|---|---|---|---|
| Without this change | 123 MB | 127 MB | 129 MB |
| With this change | 11 MB | 18 MB | 13 MB |

Steps: `long-change-list.yaml`, 4 of 4 steps passed in every run. None of these runs crashed, with or without the change. The out-of-memory crash was seen earlier, once in two tries, with 2,949 files left by an interrupted pull.

## Other lists, same vault

- Tablet-style Changes pane (phone in landscape): opened, 17 MB.
- Commit sheet: the file list scrolls inside the sheet and the buttons stay reachable, 21 MB. The Argent step waiting for the first file row timed out after 20 s, and the list was on screen shortly after. Whether it is as slow without this change was not measured.

Screenshots: `pixel-2949-changes.png`, `pixel-commit-sheet-and-wide-pane.png`.

## Tests

- `:core:test` 804 passed, `:app:testDebugUnitTest` 275 passed.
- `FileNavigationTest` on the Pixel, portrait: the new `longChangeListBuildsOnlyTheRowsNearTheScreen` passed 2 of 2. `externalWorkingFileChangesRefreshTheOpenGitListAndDiffPreview`, `vaultBrowserEditorBackAndGitDiffStayConnected` and `conflictedRowKeepsItsRequestedPathAcrossRecreation` passed.
- `initialCommitCanBeCreatedLocallyWithoutARemoteOrAccount` failed 2 of 2 both with and without this change on this phone: it expects the file unchecked in the commit sheet.
- Android 17 needs Espresso 3.7.0 for these tests. The project uses 3.5.1, so the QA build overrode it.

## Not checked

The split-screen list and the tabletop commit list on a device.
