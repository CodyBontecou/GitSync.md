---
status: merged
covers: [pr#620]
tested: e7bd4e8fc210d15595a244ead10c3e3489eb6092
updated: 2026-12-31
---

# Android: app killed in the middle of a pull

PR #620 merged as a3345e2a7f1b09096fa74a4bf2785626f170f45d.

Pixel 7, Android 17, debug build under a separate app ID, driven by a throwaway debug receiver (not committed). The vault has 6,000 generated notes and a remote on the phone; the incoming commit changes all of them. A background pull was started and the process killed itself (SIGKILL) while files were being replaced, about halfway.

| Build | After the kill | Next runs |
|---|---|---|
| Before this change (e0208e60) | Old commit, some new files, `index.lock` | WorkManager's retry and the next pass both stopped at "local changes". The vault offered to commit 2,949 files nobody had edited. |
| First version of this change (e9c834f5) | Same, plus the new record | WorkManager's retry removed the lock, put the files back and completed the pull. No action on the phone. |
| Tested commit | Same | Same. Killed 16:31:37, pull finished 16:33:45, reported as updated. `recovered-run.txt` |

The QA build also contained PR #621, which only changes list screens.

## Tests

`:core:test` 817 passed, `:app:testDebugUnitTest` 275 passed. New: `InterruptedPullTest` (10) and three cases in `IncomingUntrackPullTest`. With the recovery call removed, 6 of the 10 fail.

## Not checked

- On a device: a kill during the download, a kill between the index write and the branch move, and a kill while edits are set aside. The last two are covered by unit tests.
- A vault on shared storage.
- Vaults stuck before this change have no record and are not repaired.
