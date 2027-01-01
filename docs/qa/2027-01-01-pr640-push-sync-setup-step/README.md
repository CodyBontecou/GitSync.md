---
status: merged
covers: [pr#640]
tested: bb36a7a754e725d2f1eb75a251ab60bb9700a365
updated: 2027-01-01
---

# Push Sync step after turning on Background Sync

Merged in `454a55691525a10ea5047ff5ced2a60a4cede97f`.

iPhone 18 Pro simulator, debug build, English. Fictional GitHub vaults (`-FileBrowserUITest`). Nothing was sent to the production relay or GitHub: the e2e test uses a closed local port, and the connection cases used a local stand-in relay.

| Case | How | Result |
|---|---|---|
| GitHub vault, not connected | e2e | Step appears. Not now closes it and Background Sync stays on |
| No vaults | e2e | No step |
| Connection fails | by hand | Step stays open and shows the error |
| Connects from the step | by hand | Step closes |
| Already connected | by hand | No step |

The screenshots were taken just before the last change, which only affects when the step closes or is skipped. All five cases were run on the tested code except "Connection fails", which was run just before that change.

## Tests

- `argent e2e run background-sync-push-sync-step --platform ios --device <id>`: 2 passes in a row, 17 steps.
- `issue518-background-refresh-off-blocker`, `issue518-last-background-run`, `issue111-automatic-sync-crash-pause`: pass.
- `testBackgroundSyncBehaviorPersistsAndResetsSafeDefaults` (UI test): passes.
- `SyncMDTests`: 813 of 814 pass. `AppUnlockStoreKitTests/testPurchaseUnlocksAndRestoreUnlocksAFreshInstall` failed in both full runs on this Mac and passed when its class ran alone.

## Not checked

The real GitHub page and the production relay from this step, and a physical iPhone.
