---
status: active
covers: [issue#201]
tested: af120e0da0e3802fce42d83af6c84e5ba17d79ec
updated: 2026-12-04
---

# Check out remote-only branches (issue #201)

QA for checking out a branch that exists only on the remote (for example one pushed from a computer) as a local branch that tracks it.

## What changed

- `LocalGitService.checkoutRemoteBranch(remoteName:)` works like `git switch feature-x`. If a local `feature-x` exists, it checks that branch out. Otherwise it creates `feature-x` at `origin/feature-x`, sets that as its upstream, and checks it out. Uncommitted changes block it with the same message as a local branch switch.
- Branch picker (Git tab › Switch): remote-only branches are listed under "On remote" with "Check out from origin/…". A Fetch button refreshes the list. The Branches screen has a Check out button on remote-only rows.

## Results

| Check | Result |
| --- | --- |
| Full `SyncMDTests` on `5221848f` (iPhone 17 simulator) | 685 tests, 0 failures, 2 skipped (`ios-unit-tests-5221848f.txt`) |
| `testCheckoutRemoteOnlyBranchCreatesTrackingBranchThatPullsAndPushes` | Pass. Real repos: fetch lists the branch; a dirty tree blocks the checkout and creates no branch; checkout sets the upstream, 0 ahead / 0 behind, working tree matches; push lands on the remote branch; pull fast-forwards from it; an existing local branch is reused, not moved; a missing remote branch fails |
| `issue201-checkout-remote-branch` e2e on `af120e0d` | PASS 24/24, twice in a row, no warnings (`e2e-run-af120e0d.txt`) |

Command: `argent e2e run issue201-checkout-remote-branch --platform ios --device <simulator udid>` on an iPhone 17 simulator with a Debug build. The test uses the `-UITestGitToolsFixture remote-branch` fixture: a local file:// bare remote that gets `desktop/feature-x` after the vault is cloned. No network, accounts or personal data.

Coordinate exceptions: the vault row, the Git and Files tabs, the Switch button, the remote branch row and the notes folder are tapped by point. Their SwiftUI ids are not in the simulator runner's tree (same constraint as the issue180 tests). Each tap is followed by a wait that proves it landed.

## Screenshots

1. `01-picker-before-fetch.png`: the picker before Fetch shows only local branches.
2. `02-picker-after-fetch-on-remote.png`: after Fetch, `desktop/feature-x` is under "On remote".
3. `03-checked-out-tracking-branch.png`: after tapping it, the Git tab shows `desktop/feature-x` tracking `origin/desktop/feature-x`.

## Not covered on device

Push and pull on the new branch are covered by the unit test against real repositories, not by the e2e test. The Android app is unchanged: Android does not have remote-only branch checkout yet, recorded in `android/FEATURE_PARITY.md` ("Remote-only branch checkout as a tracking branch") for a follow-up.
