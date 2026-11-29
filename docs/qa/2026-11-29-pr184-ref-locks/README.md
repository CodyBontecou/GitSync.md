---
status: active
covers: [pr#184, issue#180]
tested: db4eaa02bbbf25ab35f530864bd3860fd40ba596
updated: 2026-11-29
---

# Git ref locks on fast-forward pull (issue #180, PR #184)

Device QA for the lock changes in PR #184: ref-lock retry, the path-and-reason error, the app's own lock journal (`.git/gitsync-locks.json`) and the Remove Lock flow. It adds the Argent e2e coverage the PR description listed as not done.

## Rerun on `db4eaa02` (journal: relative paths, per-install ID)

`db4eaa02` stores journal paths relative to `.git` and tags each entry with a per-install ID, so a journal synced between devices only loses this device's entries.

| Check | Result |
| --- | --- |
| Full `SyncMDTests` | 630/630, including the new `testMovedRepositoryStillClearsRecordedLocks` and `testOtherDevicesJournalEntriesAreLeftUntouched` (`ios-unit-tests-db4eaa02.txt`) |
| `issue180-own-stale-locks` | PASS 12/12; the fixture now plants relative paths (`e2e-own-stale-locks-run-db4eaa02.txt`) |
| `issue180-foreign-head-lock` | FAIL at step 21 of 33; steps 1 to 20 passed (`e2e-foreign-head-lock-run-db4eaa02.txt`) |

These ran on the isobot job's iPhone 17 simulator (iOS 27.2), not the iPhone 18 Pro pool simulator: the builder may only use its own job devices. In `issue180-foreign-head-lock`, the steps this change touches passed: Pull fails with "Could not lock .git/HEAD.lock: the lock file already exists (created 5 seconds ago)…", the foreign `HEAD.lock` stays on disk, and the GIT BRANCH LOCKED card shows. After that comes the coordinate tap on Remove Lock, recorded on the iPhone 18 Pro. On the iPhone 17 its confirmation never showed up in the runner's tree, including in a retry with this device's coordinates. Argent warned that native modals can be missing on a simulator it did not boot. **This test still needs a rerun on the iPhone 18 Pro pool simulator.**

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

- Neither test was run against a build without the fix.
- No physical device run: the fixture launch argument replaces the vault list, so it must stay on a simulator.
