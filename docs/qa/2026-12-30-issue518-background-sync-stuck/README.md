---
status: merged
covers: [pr#595, issue#518]
tested: 5a264726bf2414ea41bafeaf5aede0f287b11893
updated: 2026-12-31
---

# Background Sync stuck on an old warning

PR #595 merged as 2b536efe14272ad294d264094a24a7caba0050ca. Issue #518 stays open until the reporter confirms.

A user on 3.0.8 saw "Attention required" for days on iPhone and iPad, got new-commit alerts, and nothing synced by itself.

## Setup

iPhone 18 Pro simulator, iOS 27.3, DEBUG build, local fixture vaults only.

## Results

- Unit tests (`SyncMDTests`): 810 run, 0 failures, 2 skipped (StoreKit purchase tests).
- Passing e2e tests: `issue518-crash-pause-on-vault` (new), `issue111-automatic-sync-crash-pause`, `issue518-background-refresh-off-blocker`, `issue518-last-background-run`, `issue130-finish-stale-pull`, `issue520-pull-after-interrupted-pull`, `issue111-detached-head-pull`, `qa-pull-conflict-keeps-local`, `qa-pull-stale-commit-guard`.
- Failing e2e test: `pr168-german-background-sync`, at a coordinate tap. The Hintergrund-Sync row now sits lower in Settings, below the Full Access section, which this change doesn't touch.
- `home-automatic-sync-paused.png`: Home after a simulated crash.

The e2e tests ran on builds with the same app code as the tested commit; only a unit test changed after them.

## Physical iPhone (Wi-Fi)

iPhone 17 Pro, DEBUG build installed over TestFlight 3.0.5, driven from a MacBook over the local network. No fixture launch arguments: they would replace the real vault list. Automatic push was off.

- A local, uncommitted variant of `issue518-crash-pause-on-vault` passes (19 steps): pause on Home and on the vault, Resume, then no pause after a pause left by an older version.
- The Resume half run alone (12 steps) recorded a new successful sync at that moment, so Resume syncs a real vault.
- Launching and going straight to the Home Screen also recorded a successful sync. It took about a second; the cut-off test below covers a long one.
- The vault list, exclusions and commits were unchanged afterwards.

### Background runs

Checked against the app's own run history and the vault's commit. The slow and scheduled tests used a throwaway vault on a rate-limited Git server on the same Wi-Fi.

- **Push wake (DEBUG build): pass.** With the app in the background, a commit was pushed to a private test repository at 13:19:26. The phone recorded a push run at 13:19:27 that pulled it in 1.3 s.
- **iOS cuts off a sync after leaving the app (DEBUG build): pass.** iOS stopped a slow pull about 27 s after going Home. The vault stayed on its old commit and said "iOS stopped the last sync before it finished. Open GitSync.md to let it finish." Reopening the app finished the pull and cleared the message.
- **Scheduled wake (Release build): pass.** The app went to the background at 13:27:40. iOS woke it at 15:01:35, and it pulled the waiting commit in 0.8 s.
- **iOS cuts off a sync during a scheduled wake: not observed.** A slow commit was waiting from 15:02, but the phone recorded no further wake by 21:57, when the test was stopped. The history from the previous build also has long gaps (over 4 hours one afternoon), and this PR doesn't change how wakes are requested.

### Debug build crash

Opening Vault settings crashed the DEBUG build in its only try: a main-thread stack overflow in `SettingsView.backgroundSyncSection`, a file this PR doesn't change. A Release build of the same branch opened the screen, also in one try. The DEBUG build of `main` wasn't tested.

## Not covered

- iOS cutting off a sync during a scheduled or push wake on a physical iPhone. That trigger is covered by unit tests only; it records the result with the same code as the cut-off seen above.
- That a sync runs after an update lifts the pause is a unit test (`testCrashPauseIsLiftedOncePerAppVersion`): the e2e fixture adds its vault after the launch pass.
- The reporter's device: a crash pause is the likely cause, not a confirmed one.

## Replay

```sh
argent e2e run issue518-crash-pause-on-vault --platform ios --device <sim>
argent e2e run issue111-automatic-sync-crash-pause --platform ios --device <sim>
```
