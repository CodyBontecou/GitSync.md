# Reviewing GitSync.md

GitSync.md runs real Git on people's note vaults (often Obsidian) on iOS and Android, so a bug here loses someone's
notes or their credentials. A change fails when it does any of these:

- **Loses or overwrites user files.** Pulls are fast-forward only; local edits block the pull or are carried over,
  never discarded. A force checkout, reset or file removal in `Sync.md/Services/LocalGitService.swift` follows a
  clean-tree check or touches only paths the user chose to discard. Removing a repo keeps its files by default
  (`deleteLocalFiles: false`, `Sync.md/Models/AppState.swift`). Editor and rename writes go through
  `CoordinatedFileMutation`, which rechecks the file so an edit made in another app meanwhile is not clobbered.
- **Rewrites remote history or does more on its own.** Nothing force-pushes (`pushHeadToNewBranch` fails rather than
  overwrite; "Known non-features" in `docs/features/FEATURESET.md`). Background Sync
  (`RepositoryReconciliationRunner` in `RepositoryPushRunner.swift`, Android `services/background/BackgroundSyncRunner.kt`)
  never merges, rebases, switches or creates branches, resolves conflicts or force-pushes. Pull and publish consent are
  separate, and revoking one stops a run already in flight (`BackgroundSyncCoordinator.swift`). Widget, Control Center
  and notification taps are pull-only. Widening any automatic path must be exactly what the issue asks for.
- **Skips the repository lease or touches another app's locks.** Every Git operation on a working copy holds the
  per-path lease (`RepositoryOperationCoordinator`; Android `services/git/RepositoryOperationCoordinator.kt`), and
  composite workflows use `SerializedGitRepository.withLease`. Only lock files recorded in `GitOwnLockJournal`
  (`LocalGitService.swift`) are removed automatically; an unrecorded lock may belong to Obsidian Git and is reported
  to the user, never deleted.
- **Leaks or weakens credentials.** iOS keeps tokens and keys only in the Keychain (`KeychainService.swift`,
  `AfterFirstUnlockThisDeviceOnly`, updated in place). Android encrypts them with an AndroidKeyStore key
  (`security/RepositoryCredentialStore.kt`); a new prefs file holding tokens, trust or repo paths is excluded in both
  `res/xml/backup_rules.xml` and `data_extraction_rules.xml`. Credentials never go into plain prefs, remote URLs or
  `.git/config` (`RemoteCredentialMigration.kt`), callback URLs (`ObsidianCredentialHandoff.swift`) or logs. SSH host
  keys are pinned per algorithm on first use (`GitLFSSSHHostKeyTrust.swift`); nothing auto-accepts a changed key.
- **Sends vault data off the device.** Setup counts send only the fixed name/label pairs in `AppMilestones.swift`
  and `docs/analytics/app-milestones.md` (no identifiers, URLs, paths, names, file contents or free text). The Push Sync relay stores repository names, installation ids and APNs
  registration only, and logs counts and error kinds only (`push-worker/README.md`).
- **Breaks the build number or the unlock.** `CURRENT_PROJECT_VERSION` stays a 12-digit `YYYYMMDDHHMM` value, equal
  in every entry of `Sync.md.xcodeproj/project.pbxproj` (`build-number-guard.yml`): `AppUnlock.swift` recognises paid
  buyers by comparing builds against `firstFreeBuild`. Changing that constant, `productID`, what needs the unlock, or
  Android's `HARD_PAYWALL` (`android/app/build.gradle.kts`) goes to the owner. No `.storekit` ships in Release.
- **Fixes one platform silently.** iOS (`Sync.md/`, libgit2) and Android (`android/`, JGit) implement the same
  behaviours, and fixes land as paired PRs (#131/#139, #133/#150). A behaviour change says whether the other platform
  needs it (`android/FEATURE_PARITY.md`). Site copy never promises Android has every iPhone feature or that
  background sync is guaranteed (`site/agent-instructions.md`, `site/pricing.md`).
- **Changes Git behaviour without a test.** Engine changes get a `SyncMDTests` case on a temporary local repository
  (`defer` cleanup, `commitLocalFixtureChanges` unless push is under test, no real remotes; README "Testing").
  Android logic gets one under `android/core/src/test`.
- **Commits private QA evidence.** QA follows `CLAUDE.md`: one `docs/qa/<date>-<pr|issue><n>-<slug>/` folder with
  the status header, no logs, nothing over 1 MB, owned fixtures (`syncmd-uitest-fixtures/*`) and no real vault content
  or repository names. Shipped feature changes update `docs/features/FEATURESET.md` and the README.

Every concern cites a file and line.

Skip: `libgit2.xcframework/`, lockfiles (unless a dependency changed on purpose), translated strings in
`Localizable.xcstrings` and `android/app/src/main/res/values-*/`, screenshots and social images, sitemap and SEO
mechanics (`scripts/check_site_seo.py` checks them) and QA folder layout (`qa-hygiene` checks it).
