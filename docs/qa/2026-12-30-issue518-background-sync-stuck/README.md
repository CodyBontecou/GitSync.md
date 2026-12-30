---
status: active
covers: [pr#595, issue#518]
tested: 5a264726bf2414ea41bafeaf5aede0f287b11893
updated: 2026-12-30
---

# Background Sync stuck on an old warning

A user on 3.0.8 saw "Attention required" for days on iPhone and iPad, got new-commit alerts, and nothing synced by itself.

## Setup

iPhone 18 Pro simulator, iOS 27.3, DEBUG build, local fixture vaults only.

## Results

- Unit tests (`SyncMDTests`): 810 run, 0 failures, 2 skipped (StoreKit purchase tests).
- Passing e2e tests: `issue518-crash-pause-on-vault` (new), `issue111-automatic-sync-crash-pause`, `issue518-background-refresh-off-blocker`, `issue518-last-background-run`, `issue130-finish-stale-pull`, `issue520-pull-after-interrupted-pull`, `issue111-detached-head-pull`, `qa-pull-conflict-keeps-local`, `qa-pull-stale-commit-guard`.
- Failing e2e test: `pr168-german-background-sync`, at a coordinate tap. The Hintergrund-Sync row now sits lower in Settings, below the Full Access section, which this change doesn't touch.
- `home-automatic-sync-paused.png`: Home after a simulated crash.

The e2e tests ran on builds with the same app code as the tested commit; only a unit test changed after them.

## Not covered

- Real background wakes on a physical iPhone. Timeouts are covered by unit tests only.
- That a sync runs after an update lifts the pause is a unit test (`testCrashPauseIsLiftedOncePerAppVersion`): the e2e fixture adds its vault after the launch pass.
- The reporter's device: a crash pause is the likely cause, not a confirmed one.

## Replay

```sh
argent e2e run issue518-crash-pause-on-vault --platform ios --device <sim>
argent e2e run issue111-automatic-sync-crash-pause --platform ios --device <sim>
```
