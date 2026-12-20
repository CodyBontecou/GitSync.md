# App milestones (anonymous setup counts)

Owner decision, 2026-12-12: the GitSync.md apps send **anonymous milestone counts** so we can see where new users
leave onboarding, reach their first vault, open the unlock sheet and buy. Every isolated.tech app sends the same kind
of counts (the Health.md contract is the reference).

This **replaces** the pseudonymous onboarding funnel that earlier versions sent with an app-generated installation
ID to `https://sync-md-onboarding-analytics.costream.workers.dev` (`Sync.md/Analytics/`, removed). The app deletes
that funnel's stored state on upgrade (installation ID, event queue): see `RetiredAnalyticsCleanup` in
`Sync.md/Analytics/AppMilestones.swift`. The old Worker (`worker/onboarding-analytics/`) is untouched, because old
app versions still send to it; retiring it is a separate owner decision.

The server is the shared first-party Worker ([isolated-analytics](https://github.com/CodyBontecou/isolated-analytics),
"App milestones"), mounted on gitsync.md.

## What is sent

```http
POST https://gitsync.md/_i/v1/app-events
Content-Type: application/json

{ "consent": "default", "platform": "ios", "version": "3.0.6",
  "events": [{ "name": "onboarding_step", "label": "welcome" }, { "name": "github_sign_in", "label": "succeeded" }] }
```

- `consent`: `default` (opt-out region, the user hasn't turned it off) or `explicit` (the user chose Allow).
- `platform`: `ios` (iPhone and iPad), `macos` (the same app running on an Apple silicon Mac) or `android`.
- `version`: the marketing version, `MAJOR.MINOR[.PATCH]` only. A version with any suffix (`-debug`, `-e2e`) is
  never sent.
- `events`: 1–20 milestones. A milestone is a `name` and a `label` (`""` when it has none). Body ≤ 4000 bytes.

**Never sent or stored:** repository names, URLs, paths or contents, branch names, commit messages, author names or
emails, GitHub usernames, tokens or keys, file or folder names, prices, product IDs, account, device, install or
session identifiers, advertising IDs, timestamps, error text. The server stores only a daily count per site,
platform, version, country (from Cloudflare), consent basis, name and label. It does not store the IP address or user
agent. Counts are kept 400 days.

## Once per install

Each `name`/`label` pair is sent **at most once per install**. The app keeps the set of pairs it already recorded in
a file excluded from backups, so a count means "installs that reached this milestone". Reinstalling starts a new set.
Nothing links two milestones from the same install on the server.

## Milestones

The server allowlist must match this table exactly (Worker `src/sites.ts`, `GITSYNC_APP_EVENTS`). Add a milestone to
both in the same change. The platform columns say which labels each app can send; a label one platform never sends is
still allowed for all.

| name | labels | when | Apple (iOS/macOS) | Android |
|---|---|---|---|---|
| `onboarding_step` | `welcome`, `other_ways`, `token`, `save_location` | an onboarding screen appeared: the welcome screen (in an opt-in region, right after **Allow** on it); "SSH, token or another host" (other sign-in choices); the personal access token form; the default save location step | all | all |
| `github_sign_in` | `succeeded`, `cancelled`, `failed` | "Continue with GitHub" from onboarding finished: signed in, the person closed the GitHub sheet, or it failed | all | all |
| `token_sign_in` | `succeeded`, `failed` | sign-in with a personal access token from onboarding finished | all | all |
| `onboarding_done` | `github`, `token`, `no_github`, `demo` | onboarding finished, by how the person got in (GitHub sign-in, token, "Continue without GitHub", demo vault) | all | all |
| `save_location` | `default`, `custom` | onboarding finished with the app's default save folder or a folder the person chose | all | — |
| `first_repo` | `cloned`, `linked` | the install's first successful clone; the first existing local repository linked | all | all |
| `first_sync` | `pull`, `push` | the install's first successful foreground pull; first successful push | all | all |
| `paywall_view` | `vault_check`, `discover_repos`, `suggested_repo`, `publish_folder`, `link_local_repo`, `other` | the unlock sheet appeared, by what opened it (vault check "Unlock & clone"; repository discovery; a suggested repository; publishing a folder; linking an existing clone; anything else) | all but `other` | `vault_check`, `discover_repos`, `publish_folder`, `other` |
| `paywall_price` | `loaded`, `unavailable` | the unlock sheet's store product loaded, or could not load (the buy button can only fail) | all | all |
| `paywall_tap` | `lifetime` | the unlock sheet's buy button was tapped | all | all |
| `purchase_done` | `lifetime`, `restored` | the app was unlocked by a purchase from the unlock sheet, or by Restore purchase | all | all |
| `purchase_issue` | `cancelled`, `pending`, `failed`, `restore_not_found` | a purchase from the unlock sheet was cancelled, is waiting for approval (Ask to Buy) or failed; Restore found nothing (`restore_not_found`) or could not reach the App Store (`failed`) | all | all |

The demo vault never counts as `first_repo` or `first_sync`.

### Where the milestones come from

The labels reuse the steps of the removed onboarding funnel, which the owner had already chosen as the interesting
points: `sync_onboarding_step_viewed` (`welcome`, `account_choice` → `other_ways`, `personal_access_token` → `token`,
`save_location`), `sync_onboarding_auth_completed` (by method and outcome → `github_sign_in`, `token_sign_in`),
`sync_onboarding_completed` (auth method → `onboarding_done`, save location → `save_location`), `sync_paywall_viewed`
(context → `paywall_view`, product load → `paywall_price`), `sync_paywall_purchase_started` → `paywall_tap`,
`sync_paywall_purchase_completed` / `sync_paywall_restore_completed` → `purchase_done` / `purchase_issue`. The funnel
had no "first value" step; `first_repo` and `first_sync` add it. Error categories, auth "started" events and build
numbers are not carried over.

## Consent

The rule is the website's (gitsync.md privacy policy):

- The app asks `GET https://gitsync.md/_i/region` and caches `{ "rule": "opt-in" | "opt-out" }`. If it can't get an
  answer it treats the person as **opt-in** and asks again on the next launch.
- **Opt-out regions** (most of the world): on by default. The welcome screen shows one line: "Anonymous setup counts
  help improve GitSync.md. Turn off in Settings."
- **Opt-in regions** (EEA, UK, Switzerland, unknown): nothing is recorded or sent until the person taps **Allow** on
  the welcome screen's one-row prompt ("Share anonymous setup counts to help improve GitSync.md?" — **No thanks** /
  **Allow**) or turns the Settings switch on. "No thanks" or ignoring the prompt keeps it off.
- **Settings › Privacy › Share anonymous setup counts** ("Counts which setup steps are reached. No personal data or
  identifiers."): one switch on every platform. Turning it off deletes the unsent queue at once.
- Milestones reached while the region lookup is still in flight are held in memory only and kept if the answer is
  opt-out, dropped otherwise. Nothing is recorded before a decision in opt-in regions, so nothing is sent later
  "retroactively".

## Where it is off

- The widget, Shortcuts / App Intents, Background Sync, Push Sync and the Obsidian plugin record nothing:
  `first_repo` and `first_sync` count only while the app is in the foreground (an x-callback-url run that brings the
  app forward can count as the first pull or push).
- **Debug, UI-test, e2e and marketing-capture builds** never send: they log the batch instead (os.Logger subsystem
  `bontecou.Sync-md`, category `AppMilestones`; Android logcat tag `AppMilestones`). Unit-test processes record
  nothing. QA asserts on that log, not on server counts.
- QA can force the region rule in Debug builds with the launch argument `-UITEST_ANALYTICS_REGION opt-in|opt-out`.

## Delivery

Milestones go into a small local queue (at most 50 pairs; new ones past that are dropped) and are sent in batches of
at most 20 when onboarding moves to another step, when the app goes to the background, and on the next launch. `204`
clears the batch, `400` drops it (it can never succeed), anything else or no response keeps it for the next trigger.
No retry loop and no background job just for this.

## Android

The Google Play app (`com.bontecou.syncmd`, `platform: "android"`) sends these pairs. The first-run flow is one welcome
screen with three ways in; "Continue with GitHub" opens the sign-in screen (browser sign-in, personal access token, demo
vault, then the default clone folder). Only the sign-in opened from the welcome screen counts as onboarding.

| name / label | Android trigger |
|---|---|
| `onboarding_step` `welcome` | the welcome screen appeared (in an opt-in region, also right after **Allow** on it) |
| `onboarding_step` `other_ways` | "SSH, token or another host" on the welcome screen (opens the remote URL clone screen) |
| `onboarding_step` `token` | the personal access token form of the first-run sign-in appeared |
| `onboarding_step` `save_location` | the first-run sign-in succeeded and its "save clones in" page (default folder, no choice) appeared |
| `github_sign_in` `succeeded` / `failed` / `cancelled` | the first-run browser sign-in signed in, showed an error, or the person backed out while it waited for the browser |
| `token_sign_in` `succeeded` / `failed` | a token submitted in the first-run sign-in was accepted or refused |
| `onboarding_done` `github` / `token` | with the matching sign-in success |
| `onboarding_done` `no_github` | "SSH, token or another host" (the way in without GitHub sign-in) |
| `onboarding_done` `demo` | "Look around with a demo vault" on the welcome screen, or the demo vault from the first-run sign-in screen |
| `first_repo` `cloned` | a new clone was registered (GitHub picker, remote URL, clone recovery, re-clone from history) |
| `first_repo` `linked` | Local repositories › add discovered working copies (not the demo vault) |
| `first_sync` `pull` | a vault Pull / Fetch & update / Finish update, the Pull screen, Pull then push, or Sync all pulled successfully |
| `first_sync` `push` | a vault Push / Commit & push / Push to branch, Pull then push, a confirmed remote-merge push, or Sync all pushed |
| `paywall_view` `vault_check` | the vault check's "Unlock & clone" (GitHub picker, clone screen, remote URL clone) |
| `paywall_view` `discover_repos` | Local repositories › "Add selected" while locked |
| `paywall_view` `publish_folder` | Publish a folder while locked |
| `paywall_view` `other` | Settings › Full access |
| `paywall_price` `loaded` / `unavailable` | the unlock sheet asked Google Play for the product: an offer, or none |
| `paywall_tap` `lifetime` | the unlock sheet's buy button |
| `purchase_done` `lifetime` / `restored` | Play reported the unlock purchase; Restore purchase unlocked the app |
| `purchase_issue` `cancelled` / `pending` / `failed` / `restore_not_found` | Play's purchase result (`USER_CANCELED`, `PENDING`, any error or the store sheet could not open); Restore found no purchase (Play reachable) |

Never sent by Android: `save_location` (`default`/`custom`): the first-run sign-in shows the default clone folder
without a choice, so the count would only repeat `onboarding_done`. `paywall_view` `suggested_repo` and
`link_local_repo`: Android has no suggested repositories and links existing clones only through repository discovery.
The demo vault (`filesDir/sample-workspace`) never counts as `first_repo` or `first_sync`; Background Sync, Push Sync,
widgets, tiles, shortcuts, the Pull All screen and x-callback runs send nothing.

- **Code:** `android/app/src/main/kotlin/com/bontecou/syncmd/milestones/` (`AppMilestones.kt` recorder and
  `Milestones` facade, `MilestoneContract.kt` table, `MilestoneLabels.kt` mappings, consent, ledger, payload, store,
  transport); welcome row and Settings switch in `ui/components/MilestoneConsentParts.kt` and `ui/screens/SettingsScreen.kt`
  (Privacy group). Installed in `SyncMdApplication`. Unit tests: `android/app/src/test/kotlin/com/bontecou/syncmd/milestones/`
  (`MilestoneContractTest` checks the table above this section against the code) and `billing/AppUnlockMilestonesTest.kt`.
- **State:** `noBackupFilesDir/app_milestones.json` (region rule, choice, recorded pairs, queue). Android never backs up or
  transfers `no_backup`.
- **Delivery:** on step changes, when the last activity stops, and at launch; no WorkManager job. Release builds post with
  `HttpsURLConnection` (no redirects, no cookies, 15 s timeouts). Debug builds (`versionName` `…-debug`) only log the
  body with logcat tag `AppMilestones`; the sender is never called.
- **QA region override (debug builds only):** `syncmd://qa-fixture/analytics?region=opt-in|opt-out&reset=1&onboarding=1`
  (or intent extras `syncmd.analyticsRegion`, `syncmd.analyticsReset`, `syncmd.onboarding`), handled by
  `debug/QaFixtures.kt`. `region` forces the rule for the process, `reset` clears the choice, recorded set and queue,
  `onboarding` reopens the welcome screen. E2E tests: `.argent/e2e/android-analytics-consent-opt-in.yaml`,
  `.argent/e2e/android-analytics-consent-opt-out.yaml`.
- **UI ids** (resource-ids in debug builds): `onboarding-analytics-notice`, `onboarding-analytics-prompt`,
  `onboarding-analytics-allow`, `onboarding-analytics-decline`, `settings-analytics-toggle`.
- **Google Play Data safety:** App activity › **App interactions**: *collected*, *not shared*, *processed ephemerally: no*,
  *optional* (people can turn it off), purpose **Analytics**; data is encrypted in transit. No other data type changes.
  Firebase Analytics stays disabled in the manifest.

## Reading the numbers

`pnpm report gitsync 30` in `isolated-analytics` prints "App milestones" by platform. Compare each step's count with
the step before it per platform. Counts include only people with sharing on, so compare ratios, not totals with store
installs.

## Store disclosures

- **App Store privacy label:** Usage Data › **Product Interaction**, *not linked to the user*, *not used for
  tracking*, purpose **Analytics**. The old funnel's **Device ID** (Analytics) and linked Product Interaction answers
  go away once no supported version sends the installation ID; until the owner retires the old Worker, keep the label
  conservative (see `docs/premium-v1-app-privacy.md`).
- **Privacy manifest** (`Sync.md/PrivacyInfo.xcprivacy`): `NSPrivacyCollectedDataTypeProductInteraction`, not linked,
  not tracking, purpose Analytics. Device ID keeps only App Functionality (Push Sync).
- **Google Play Data safety:** App activity › **App interactions**, *collected*, *not shared*, *optional* (people can
  turn it off), purpose **Analytics**, encrypted in transit.
- The privacy policies (`site/privacy.html`, `site/privacy-android.html`) have an "Anonymous setup counts" section
  matching this page.
