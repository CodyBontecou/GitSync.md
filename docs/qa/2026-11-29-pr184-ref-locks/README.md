---
status: merged
covers: [pr#184, issue#180]
tested: 95eaf9bb22f3f320c69e65407e5789c32b1b86b3
updated: 2026-11-30
---

# Git ref locks on fast-forward pull (issue #180, PR #184)

Device QA for the lock changes in PR #184: ref-lock retry, the path-and-reason error, the app's own lock journal (`.git/gitsync-locks.json`) and the Remove Lock flow. It adds the Argent e2e coverage the PR description listed as not done.

## Merged

PR #184 merged on 2026-11-30 as `933dfa62c081ed47bbdcf411376e5a7b21e3716a` (squash). The merge picked up main at `5e088688` (site and dependency changes only, no app code), and CI passed on that head. Issue #180 stays open until the reporter confirms the fix on the 3.0.4 TestFlight build from this merge.

## Rerun on `95eaf9bb` (eighth review)

`95eaf9bb` fixes the eighth code review of PR #184:

- Index locks are journaled only where a section spans them (fast-forward, commit) or the operation is long (discard). The stage, untrack, folder-publish and pre-push/transport checks hold `index.lock` for milliseconds; journaling them created and deleted `gitsync-locks.json` in `.git` several times per sync, which a synced vault folder can turn into conflict copies. A commit now records its index lock and ref locks in one section. If one of the short locks is left behind by a kill, it is reported like any unrecorded lock (Remove Lock).
- The one recovery attempt after a busy lock no longer counts the caller's own section as open (`recoverStaleLocks(excluding:)`), so it can clear a lock an earlier section of the same run leaked. The caller's own recorded locks are kept, and another open section still holds recovery back.
- Journal entries without an install ID count as another install's. No released build wrote them, so no device removes a lock because of one; the entry is dropped once its lock file is gone. The e2e fixture now writes the simulator app's real install ID (`Library/Application Support/gitsync-lock-install-id`).
- The index-lock wait (fast-forward, discard) and the ref-lock wait suspend the task with `Task.sleep` instead of sleeping a shared task-pool thread with `Thread.sleep`. The 3 s budget is unchanged.

| Check | Result |
| --- | --- |
| Full `SyncMDTests` | 660 tests, 0 failures. New: `testJournalEntriesWithoutInstallIDCountAsAnotherInstalls`, `testRecoveryInsideASectionClearsALeakFromEarlierInThisRun` (`ios-unit-tests-95eaf9bb.txt`) |
| `issue180-own-stale-locks` | PASS 12/12, with entries carrying the app's install ID (`e2e-own-stale-locks-run-95eaf9bb.txt`) |
| `issue180-foreign-head-lock` | PASS 31/31, one idle warning at step 21 (screen still animating as it settled; the next step's wait passed) (`e2e-foreign-head-lock-run-95eaf9bb.txt`) |

All ran on the iPhone 18 Pro pool simulator (iOS 27.2) with a Debug build of `95eaf9bb` (tested as the uncommitted tree, committed unchanged). The journal-churn reduction has no dedicated test. Neither new unit test was run against a build without the fix.

## Rerun on `f6043be8` (seventh review)

`f6043be8` fixes the seventh code review of PR #184:

- The install ID is loaded again while it is nil, instead of caching nil for the whole process. Before, a launch in the background before first unlock treated every lock it had journaled under its real ID as another device's for as long as the process lived, so pulls failed on its own `HEAD.lock` until the app restarted.
- `Section.record` resolves the lock's folder like the Git directory (`/var` vs `/private/var`). The journal entry is stored relative to `.git`, and the failed-recovery marker is cleared under the same key that recovery sets it under.
- The fast-forward and commit sections no longer run recovery after the repository was read. The repository lease and `pullPlan` recover before that, and a lock still in the way is recovered by the busy-lock retry.
- The Git tab now clears this app's own stale locks when no operation holds the repository (`RepositoryOperationCoordinator.recoverOwnStaleLocksIfIdle`), instead of hiding them until the next sync while they block another Git app on the vault. While an operation holds the repository it does not wait; that operation's lease already ran recovery.
- Ref locks are journaled once the whole transaction is locked. Before, each retry while a branch lock was busy re-locked `HEAD` and rewrote `gitsync-locks.json`, about every 100 ms for up to 3 s.

This rerun also settles the `tested:` header: the repaired `issue180-foreign-head-lock` from `b669f3dd` now has receipts from the tested head.

| Check | Result |
| --- | --- |
| Full `SyncMDTests` | 658 tests, 0 failures. New: `testRefLocksAreJournaledOnlyOnceTheTransactionIsLocked`, `testSectionRecordsLockPathGivenThroughSymlinkRelatively`, `testIdleRecoveryClearsOwnStaleLocksOnlyWhenRepositoryIsFree` (`ios-unit-tests-f6043be8.txt`) |
| `issue180-own-stale-locks` | PASS 12/12 (`e2e-own-stale-locks-run-f6043be8.txt`) |
| `issue180-foreign-head-lock` | PASS 31/31 in 2 consecutive runs. The second had one idle warning at step 16 (something still animating as the screen settled); the next step's wait passed (`e2e-foreign-head-lock-run-f6043be8.txt` is the second) |

All ran on the iPhone 18 Pro pool simulator (iOS 27.2) with a Debug build of `f6043be8`. The install-ID retry has no dedicated test: `installID` is process-wide and the before-first-unlock read failure can't be set up on a simulator. None of the new tests was run against a build without the fix.

## Rerun on `b0ee2b29` (sixth review)

`b0ee2b29` fixes the sixth code review of PR #184:

- A fast-forward takes `index.lock` before `HEAD.lock` and the branch lock, Git's own order. Before, it held both ref locks while it waited up to 3 s for another client's `index.lock`, so that client's commit could fail on `HEAD.lock`. Release order is unchanged: the index lock is released before the ref locks.
- A lock released just after the wait gave up reports "The lock was released while waiting. Try again." (25 languages). Before, the alert said "Another Git operation holds this lock." in exactly the case where no lock was left. The old string is gone.
- An index lock that opens its own journal section no longer runs stale-lock recovery before it starts, since its caller may already have read the index. It tries recovery once, only when `index.lock` is busy, as the ref path does.
- If the install ID can't be loaded or saved, that launch journals nothing. Before, it used a throwaway ID, so its leftover locks looked like another device's and were never cleared automatically.
- A `gitsync-locks.json` that still can't be decoded after 10 minutes is moved to `gitsync-locks.json.corrupt` and a fresh journal starts. Before, automatic recovery stayed off in that vault for good. The read-only status query never moves it.

| Check | Result |
| --- | --- |
| Full `SyncMDTests` | 655 tests, 0 failures. New: `testFastForwardIndexLockWaitHoldsNoRefLock`, `testUndecodableJournalIsMovedAsideAfterGracePeriod`; `testUnreadableInstallIDFileIsNotReplaced` and `testHeldRefLockReasonIsLocalized` updated (`ios-unit-tests-b0ee2b29.txt`) |
| Without the lock-order change | `testFastForwardIndexLockWaitHoldsNoRefLock` fails (a ref lock was held in 39 of 40 samples while `index.lock` was busy), so the test covers the bug |
| `issue180-own-stale-locks` | PASS 12/12 (`e2e-own-stale-locks-run-b0ee2b29.txt`) |
| `issue180-foreign-head-lock`, old version | FAIL at step 25 of 38 in 5 runs; steps 1 to 24 passed every time (`e2e-foreign-head-lock-run-b0ee2b29.txt`, `e2e-foreign-head-lock-b0ee2b29-step25.png`) |
| `issue180-foreign-head-lock`, repaired (below) | PASS 31/31 in 4 consecutive runs, no warnings (`e2e-foreign-head-lock-run-b0ee2b29-fixed.txt` is the fourth) |

All ran on the iPhone 18 Pro pool simulator (iOS 27.2) with a Debug build of `b0ee2b29`.

The `issue180-foreign-head-lock` failure was in the test, not the app. The steps this change touches passed in every run: the pull fails after the wait with "Could not lock .git/HEAD.lock: the lock file already exists", the foreign `HEAD.lock` stays on disk, and the GIT BRANCH LOCKED card shows. Step 24 is the coordinate tap on Remove Lock at y 0.333. After the swipes that were meant to put the list at a fixed offset, `describe` put the button's frame at y 0.255 to 0.305 in two runs and back near 0.333 in three, and the tap still missed. No UI code changed since `66fe62cf`, where the test passed. The swipes pinned the list to its bottom edge, and the content below the card loads later, so that edge moved between runs.

**Repair.** The test no longer scrolls. Right after the Git tab tap the vault screen is still at its top. The top of Remove Lock is on screen there, at a position set by the layout above it (frame 0.080,0.958,0.841,0.042), so the tap is at y 0.978. The confirmation popover then opens above the button, and its Remove Lock is at y 0.72. The scroll back to the top is gone too. A single momentum-free swipe from the top was tried first and also failed in 1 of 3 runs: its distance varied by about a button height. The taps are still coordinate taps, because the runner can't see this SwiftUI screen's controls, and they are tied to the iPhone 18 Pro screen.

## Rerun on `e18bf97d` (fifth review)

`e18bf97d` fixes the two important findings of the fifth code review. Both concerned own stale locks that the Git tab hid although nothing would clear them:

- Every operation under the repository lease now clears this app's own stale locks before it runs (`RepositoryOperationCoordinator.withRepository`). Before, only pull, fast-forward, commit, stage, push and discard did, so a branch switch, merge, revert, stash, tag, rebase or undo after a crashed fast-forward failed on a lock the Git tab hid, with no Remove Lock card.
- A lock that recovery tried and failed to remove (`unlink` or the old-index restore) is no longer hidden by `indexLockStatus`, so the user gets the Remove Lock card the pull error points to. The failure is remembered for the app run; a later successful recovery or a new recorded lock at that path clears it.

| Check | Result |
| --- | --- |
| Full `SyncMDTests` | 652 tests, 0 failures, 2 skipped. New: `testEveryLeasedOperationClearsOwnStaleLocksFirst`, `testOwnStaleLockIsShownOnceRecoveryFailsToRemoveIt` (`ios-unit-tests-e18bf97d.txt`) |
| `issue180-*` e2e tests | Not rerun on `e18bf97d`. The change touches no UI; the last device runs are on `66fe62cf` below |

Ran on the iPhone 18 Pro pool simulator (iOS 27.2) with a Debug build of `e18bf97d`. Neither new test was run against a build without the fix.

## Rerun on `66fe62cf` (fourth review)

`66fe62cf` fixes the fourth code review of PR #184:

- The retained old index is journaled before the publish swap, naming both the prepared index and the old one. Before, a kill right after the swap left an `index.lock` that matched no entry: it showed as a foreign lock, and Remove Lock deleted the old index while the branch still named the old commit.
- `GitIndexFileLock` journals its own lock when the caller passes no section. Commit, push, stage and discard locks left by a killed run are now cleared automatically, not only fast-forward ones.
- `indexLockStatus` no longer removes or moves files, since it runs without the repository lease. It hides this app's own stale locks; the next locked operation clears them.
- Entries another install wrote are pruned once their lock file has been gone for 24 hours.
- While a ref lock is busy, the transaction is freed between attempts, so `HEAD.lock` is not held during the wait.
- A ref lock still held when the wait runs out reports "Another Git operation holds this lock." (25 languages) instead of libgit2's English text repeating the path.
- Ending a section also drops this run's older entries for the same paths that a skipped journal write left behind.

| Check | Result |
| --- | --- |
| Full `SyncMDTests` | 650 tests, 0 failures, 2 skipped. New: `testKillRightAfterIndexSwapPutsOldIndexBack`, `testKillBeforeIndexSwapRemovesPreparedIndex`, `testStageClearsOwnIndexLockLeftByKilledRun`, `testStageKeepsForeignIndexLock`, `testForeignJournalEntryIsPrunedOnceItsLockIsLongGone`, `testSectionEndDropsOwnEntryLeftByFailedJournalWrite`, `testRefLockWaitDoesNotHoldHEADLock`, `testHeldRefLockReasonIsLocalized`. `testLockStatusClearsOwnStaleLockButKeepsReplacedFile` became `testLockStatusHidesOwnStaleLockWithoutRemovingIt` (`ios-unit-tests-66fe62cf.txt`) |
| `issue180-own-stale-locks` | PASS 12/12 (`e2e-own-stale-locks-run-66fe62cf.txt`) |
| `issue180-foreign-head-lock` | PASS 38/38 (`e2e-foreign-head-lock-run-66fe62cf.txt`) |

All ran on the iPhone 18 Pro pool simulator (iOS 27.2) with a Debug build of `66fe62cf`. The kill windows are covered by unit tests that plant the state, not by device runs: the e2e runner can't stop the app inside them. None of the new tests was run against a build without the fix.

## Rerun on `dd773edf` (third review: nits)

`dd773edf` fixes the nits from the third code review:

- An install-ID file that exists but can't be read (data protection before first unlock, an I/O error) is kept, not replaced; that launch uses a throwaway ID. Before, the file was overwritten, and this install's earlier journal entries then looked like another device's and were never cleared automatically.
- The index lock retries a lock that disappeared even when the shared 3 s budget is already used up.
- The short window between the identity check and the `unlink` in stale-lock recovery is documented as accepted.
- Translator comments for the two "Could not lock %@…" strings say the path starts at `.git/` and the reason is usually a localized sentence.

| Check | Result |
| --- | --- |
| Full `SyncMDTests` | 642 tests, 0 failures, 2 skipped. New: `testUnreadableInstallIDFileIsNotReplaced` (`ios-unit-tests-dd773edf.txt`) |
| `issue180-own-stale-locks` | PASS 12/12 (`e2e-own-stale-locks-run-dd773edf.txt`) |
| `issue180-foreign-head-lock` | PASS 38/38, with the scroll fix below (`e2e-foreign-head-lock-run-dd773edf.txt`) |

All ran on the iPhone 18 Pro pool simulator (iOS 27.2) with a Debug build of `dd773edf`. The index-lock retry with no budget left has no dedicated test: the timing can't be set up reliably.

## Flaky Remove Lock tap fixed in `issue180-foreign-head-lock`

The Remove Lock taps are coordinate taps: the e2e runner reads the UIKit view tree, and this SwiftUI screen has no views there with the card's id or text. On 2026-11-30, with the screen from step 19 showing, `assert: { visible: { id: gitIndexLock.remove } }`, `{ text: Remove Lock }` and `{ text: Pull failed }` all failed, and `native-full-hierarchy` reported `ok` with only `UIWindow` > `UITransitionView`. The test used to bring the button on screen with one swipe from wherever the list happened to be, so the button's height varied between runs and the tap sometimes landed on the "Created … ago" line above it.

Measured and run on `1e6995df` (the app code there is the same as `6d247ee5`). The test now pins the list to its bottom edge with three full swipes, then swipes back down a fixed 0.4. Remove Lock lands at the same point every time (frame 0.080,0.308,0.841,0.050; identical pixels from two different starting offsets). The confirmation popover now opens below the button, so its confirm tap moved to y 0.611. The return to the top uses two swipes: overscrolling the top much further starts a pull-to-refresh.

| Check | Result |
| --- | --- |
| `issue180-foreign-head-lock`, 3 consecutive runs | PASS 38/38 each (`e2e-foreign-head-lock-run-scroll-fix.txt` is the third). Runs 1 and 2 had one idle warning at step 26 while the popover presented; the step before it already proves the popover is visible |

## Rerun on `6d247ee5` (second review: retained old index)

`6d247ee5` fixes the second code review of PR #184:

- After the publish swap, `index.lock` holds the old index. Its journal entry now names the branch ref and the old and new commits. Recovery swaps the old index back while the branch still points at the old commit, deletes it once the branch moved, and otherwise leaves it for the user. Before, a kill between the swap and the branch update, or a failed swap back, deleted the old index and left the new index live under the old HEAD.
- Ending a locked section removes only the journal entries it wrote. Before, it could drop another section's entry for the same lock path.
- HEAD, branch and index locks share one 3 s wait, so a blocked pull holds its thread for at most 3 s instead of 9 s.
- A lock released right as the wait runs out is retried instead of reported. libgit2's fallback text shows the path from `.git` on.
- `errno` is reset before locking a ref and used only when it matches libgit2's OS error text.
- A lock's creation date is clamped to now, so a lock from a device with a fast clock never reads "created in 3 minutes".

| Check | Result |
| --- | --- |
| Full `SyncMDTests` | 641 tests, 0 failures, 2 skipped. New: `testRetainedOldIndexIsSwappedBackWhenBranchDidNotMove`, `testRetainedOldIndexIsDeletedOnceBranchMoved`, `testRetainedOldIndexIsLeftAloneWhenBranchMovedElsewhere`, `testSectionEndKeepsRetainedOldIndex`, `testSectionEndRemovesOnlyItsOwnEntries`, `testHeldLockCreationDateIsNotInTheFuture`, `testLockMessageShowsPathFromGitFolder` (`ios-unit-tests-6d247ee5.txt`) |
| `issue180-own-stale-locks` | PASS 12/12 (`e2e-own-stale-locks-run-6d247ee5.txt`) |
| `issue180-foreign-head-lock` | First run FAIL at step 21, steps 1 to 20 passed (`e2e-foreign-head-lock-run-6d247ee5-first.txt`); rerun PASS 33/33 (`e2e-foreign-head-lock-run-6d247ee5.txt`) |

All ran on the iPhone 18 Pro pool simulator (iOS 27.2) with a Debug build of `6d247ee5`. The first `issue180-foreign-head-lock` failure is in the test, not the app: after the swipe in step 17 the list stopped higher than when it was recorded. The coordinate tap at step 20 (y 0.644) then hit the "Created … ago" line above Remove Lock, whose centre was at about 0.70 (screenshot checked). This is the same step that failed on `db4eaa02`. The steps this change touches (3 s wait, "Could not lock .git/HEAD.lock: …", foreign lock kept, GIT BRANCH LOCKED card) passed in both runs. The kill-between-swap-and-ref cases have unit tests only: the e2e runner can't stop the app inside that window.

## Rerun on `43d400b8` (review fixes)

`43d400b8` fixes the code review of PR #184:

- `index.lock` is recorded in the journal again after the fast-forward swaps the new index in, and again if the index is swapped back. Before, the file at `index.lock` after the swap no longer matched its entry, so a kill between publish and finalize left a lock only Remove Lock could clear.
- The commit path passes its cancellation signal to the ref-lock retry.
- Only OS lock-file failures are reported as "Could not lock …". Other libgit2 errors keep their own message.
- A journal that exists but can't be decoded (half-synced by iCloud) is never rewritten.
- The install ID is kept in a backup-excluded file in Application Support instead of UserDefaults.
- Permission, read-only and out-of-storage reasons are localized in all 25 languages.

| Check | Result |
| --- | --- |
| Full `SyncMDTests` | 634 tests, 0 failures, 2 skipped. New: `testIndexLockIsRecordedAgainAfterIndexSwap`, `testUndecodableJournalIsNotRewritten`, `testLockJournalInstallIDIsStableAndExcludedFromBackup`, `testLockFailureReasonsAreLocalizedForCommonErrors` (`ios-unit-tests-43d400b8.txt`) |
| Without the index re-record | `testIndexLockIsRecordedAgainAfterIndexSwap` fails, so the test covers the bug |
| `issue180-own-stale-locks` | PASS 12/12 (`e2e-own-stale-locks-run-43d400b8.txt`) |
| `issue180-foreign-head-lock` | PASS 33/33, 1 warning (`e2e-foreign-head-lock-run-43d400b8.txt`) |

All ran on the iPhone 18 Pro pool simulator (iOS 27.2) with a Debug build of `43d400b8`. This settles the `db4eaa02` rerun the section below asked for. The cancellation and libgit2-error changes have no dedicated test; they are covered only by the full suite still passing.

## Rerun on `db4eaa02` (journal: relative paths, per-install ID)

`db4eaa02` stores journal paths relative to `.git` and tags each entry with a per-install ID, so a journal synced between devices only loses this device's entries.

| Check | Result |
| --- | --- |
| Full `SyncMDTests` | 630/630, including the new `testMovedRepositoryStillClearsRecordedLocks` and `testOtherDevicesJournalEntriesAreLeftUntouched` (`ios-unit-tests-db4eaa02.txt`) |
| `issue180-own-stale-locks` | PASS 12/12; the fixture now plants relative paths (`e2e-own-stale-locks-run-db4eaa02.txt`) |
| `issue180-foreign-head-lock` | FAIL at step 21 of 33; steps 1 to 20 passed (`e2e-foreign-head-lock-run-db4eaa02.txt`) |

These ran on the isobot job's iPhone 17 simulator (iOS 27.2), not the iPhone 18 Pro pool simulator: the builder may only use its own job devices. In `issue180-foreign-head-lock`, the steps this change touches passed: Pull fails with "Could not lock .git/HEAD.lock: the lock file already exists (created 5 seconds ago)…", the foreign `HEAD.lock` stays on disk, and the GIT BRANCH LOCKED card shows. After that comes the coordinate tap on Remove Lock, recorded on the iPhone 18 Pro. On the iPhone 17 its confirmation never showed up in the runner's tree, including in a retry with this device's coordinates. Argent warned that native modals can be missing on a simulator it did not boot. It passed on the iPhone 18 Pro pool simulator on `43d400b8` (above).

## Results (`7705d299`)

| Check | Command | Result |
| --- | --- | --- |
| Unit tests | `xcodebuild test … -only-testing:SyncMDTests/Issue180RefLockTests` | 10/10 (`ios-unit-tests-issue180.txt`) |
| Foreign HEAD.lock | `argent e2e run issue180-foreign-head-lock --platform ios --device <sim>` | PASS 33/33 (`e2e-foreign-head-lock-run.txt`) |
| App's own leftover locks | `argent e2e run issue180-own-stale-locks --platform ios --device <sim>` | PASS 12/12 (`e2e-own-stale-locks-run.txt`) |

All ran on the iPhone 18 Pro pool simulator with a Debug build of `7705d299`, the commit that shows lock paths from `.git` on. The first e2e pass, on `6c77877b`, showed the full path (see Findings). They use the `-UITestGitToolsFixture behind` fixture (a vault one commit behind a local `file://` remote) and are simulator only.

- **`issue180-foreign-head-lock`**: plants a `HEAD.lock` with no journal entry. Pull fails after the 3 s retry with "Could not lock .git/HEAD.lock: the lock file already exists (created … ago)". A script confirms the lock is still on disk. The Git tab shows the GIT BRANCH LOCKED card; Remove Lock and its confirmation delete the file. A second pull fast-forwards and leaves no lock files or journal.
- **`issue180-own-stale-locks`**: plants `HEAD.lock`, `refs/heads/main.lock` and `index.lock`, each recorded in the journal by an earlier session. Pull fast-forwards with no lock error, the vault is in sync on the remote's "Remote note" commit, and no lock file or journal is left.

The scripts in `.argent/e2e/scripts/issue180-*.mjs` plant and check lock files in the fixture vault. They find it through `/tmp/syncmd-uitest-fixtures/git-tools-worktree-path` and refuse any path outside a simulator container.

## Findings

- **The error alert was mostly path (fixed in `7705d299`).** On `6c77877b` the message showed the whole `/Users/…/Containers/Data/Application/<UUID>/Documents/git-tools-fixture/.git/HEAD.lock` path, which filled most of the alert and the Pull failed card. It now reads "Could not lock .git/HEAD.lock: …"; the error value keeps the full path. The same commit fixes the `GitOwnLockJournal` doc comment (entries are written right after a lock is taken, not before).
- **Root cause still unconfirmed.** The foreign-lock test shows the app now keeps a lock it didn't create and names the file. It can't tell why the reporter's `HEAD.lock` kept coming back; that still needs the reporter's vault location and the new error text.
- **Recording notes.** `tap: { text: Remove Lock }` matches the card's button behind the confirmation popover in the runner's tree, so the confirm is a coordinate tap (commented in the YAML). Taps sent while a popover or a scrolled list was still settling were dropped, so both tests wait for idle first.

## Not covered

- Neither e2e test was run against a build without the fix. The unit test for the `index.lock` re-record was (it fails).
- Killing the app between the index swap and the branch update is covered by unit tests that plant that state, not by a device run. Remove Lock on a retained old index whose branch moved somewhere unexpected still deletes it; that case is left to the user on purpose.
- Every tap in `issue180-foreign-head-lock` and `issue180-own-stale-locks` on SwiftUI controls is a coordinate tap recorded on the iPhone 18 Pro, so the tests are tied to that screen size.
- No physical device run: the fixture launch argument replaces the vault list, so it must stay on a simulator.
