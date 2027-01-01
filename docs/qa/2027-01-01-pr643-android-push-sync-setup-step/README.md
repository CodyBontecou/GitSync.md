---
status: merged
covers: [pr#643]
tested: d28daefdf72d67da637092e905aff39cccad6d54
updated: 2027-01-01
---

# Push Sync step after turning on Background Sync (Android)

Merged in `de39234d04bdf974b807403bca331b9dc1663930`.

Android 16 (API 36) emulator, debug build, English, fresh install. Vaults: the built-in sample and the public repository `octocat/Hello-World`. Nothing was sent to the production relay: the Connect cases ran with the emulator offline, and the app was uninstalled before it went back online.

| Case | How | Result |
|---|---|---|
| GitHub vault, not connected, Not now | e2e, recorded and replayed 3 times | Step appears. Not now opens Background Sync, which is on; Push Sync stays off |
| No GitHub vault | By hand | Step skipped |
| Connect GitHub, notifications declined | By hand, offline | Push Sync screen explains it and links to notification settings. Back opens Background Sync |
| Connect GitHub, notifications allowed, no network | By hand, offline | Push Sync screen shows the error and Refresh connection |
| Connect enables Push Sync and opens GitHub | Device test, fake relay | Pass |
| Already connected, or connected status arrives late | Device test, fake relay | Step skipped, or closes by itself |

Device tests: the 4 new `PushSyncTest` cases, all of `BackgroundSyncTest` and 2 `FileNavigationTest` routes pass (24). Seven older `PushSyncTest` cases fail; the same seven fail on a build of `main` at `454a5569`.

Not tested: the real GitHub page and production relay, a physical phone, other languages and large text on this step.

Replay: `argent e2e run android-background-sync-push-sync-step --platform android --device <emulator>`. It resets the debug app's vault list, so use an emulator only.

Screenshots: [turn on](01-turn-on.png), [Push Sync step](02-push-step.png), [notifications declined](03-declined.png), [offline](04-offline.png).
