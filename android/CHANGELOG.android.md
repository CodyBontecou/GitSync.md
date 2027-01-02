# Changelog

What's new in GitSync.md for Android. The app shows these entries in its What's New sheet, so write one
line of plain text per change. Format: Keep a Changelog, sections Added / Changed / Fixed, versions are the
Android versionName (app/build.gradle.kts). Optional media goes on an indented line under its bullet:
`![alt](file.mp4 "video aspect=16:9 duration=0:06")`, with the file in android/changelog-media/.
Translations go next to this file as CHANGELOG.android.<lang>.md (e.g. CHANGELOG.android.de.md).

The Android app is versioned separately from the iPhone and iPad app (Sync.md/CHANGELOG.md), so it keeps
its own history here. Entries up to 1.1.4 come from the Play release notes (app/src/main/play/release-notes,
and for 1.1.0 the en-US default.txt in commit 30e3f2b8). Not listed: 1.1.1 (no release notes in the repo),
1.0.3 and 1.0.4 (shipped on the separate paid listing md.gitsync.md) and 1.0.2 and older (the notes in the
repo are ambiguous or describe a pricing model that no longer applies).

There is no Unreleased section: write notes for the next release straight under `## [X.Y.Z]`. The app
shows a version only once it runs that versionName or newer, so notes can land before the release. The
date (`## [X.Y.Z] - YYYY-MM-DD`) is optional; add it when convenient. CI
(scripts/check_changelog_versions.py) requires an entry for the current versionName.

## [1.1.13] - 2027-01-02

### Added
- Sync all your vaults at once from a launcher shortcut or an automation app, with a summary of any that were skipped because of conflicts.
- Choose Wi-Fi only or Only while charging for each vault's Background Sync.
- Tap a commit in History to see every file it added, modified, deleted or renamed.
- Delete a folder along with everything in it, after a confirmation that shows how many items are inside.
- Background Sync now tells you when Battery Saver, Data Saver or a background restriction is holding it back, with a button to the right settings.
- If the app crashes during an automatic sync, automatic sync now pauses and lets you resume it when you're ready.

### Changed
- Turning on Background Sync now offers to connect GitHub for Push Sync, so a push to GitHub can wake the app.

### Fixed
- Choosing Git LFS or regular Git for a file now works when its name contains spaces.

## [1.1.12] - 2027-01-01

### Fixed
- If Android closes the app in the middle of a pull, your vault now recovers on the next sync instead of getting stuck on changes you never made.
- Edits that a pull sets aside are now saved first, so they aren't lost if the app is closed at that moment.
- Push Sync messages can now reach the current version of the Android app.
- Opening a vault with thousands of changed files uses far less memory, so the Changes list should no longer crash the app.

## [1.1.11] - 2026-12-31

### Changed
- Connecting Obsidian now shows you the vault, repository and account first, and nothing is set up until you tap Connect.

## [1.1.10] - 2026-12-29

### Changed
- Bug fixes and improvements.

## [1.1.9] - 2026-12-28

### Changed
- Bug fixes and improvements.

## [1.1.8] - 2026-12-26

### Added
- After you push one commit, a message appears with Undo for a few seconds, so you can quickly take it back.
- After you push several commits, a message shows how many went out, with a View button that opens History.
- You can undo a commit you made offline before it has been pushed.

### Changed
- The new Undo messages are available in English and 25 other languages.

## [1.1.7] - 2026-12-25

### Added
- When you try the demo vault, Home now has a "Use my own repo" card to help you switch to your own notes.

### Changed
- Push, Pull and Fetch buttons now use clear, consistent names in every language.
- Pull All now has the same name in the title and in every sentence that mentions it.
- Arabic count labels now keep the number at the edge so they display properly.
- Commit messages on Android now suggest the same text as on iPhone, in the commit sheet and in automatic commits.

### Fixed
- Fixed garbled and cut-off labels in 13 languages, like a Delete button showing extra text or "SSH key" showing only "SSH".
- Repaired thousands of broken translations that began with stray punctuation, ended mid-sentence or showed odd codes.
- Git remotes are no longer described as a TV remote control in some languages.
- Corrected short labels that said the wrong thing, such as Private Key reading as Public key in French.
- Corrected sentences and plurals that said the wrong thing in 25 languages.
- Safety warnings now read correctly, including Pull All never committing or pushing for you, SSH host key warnings and discard prompts.

## [1.1.6] - 2026-12-23

### Added
- Commit & push, Push, Pull and Sync now wait in a queue when you're offline and run automatically once your connection returns.
- Queued syncs still go through even if the app is closed when your connection comes back.
- Undo an offline commit right from the result message, as long as it's still your latest commit.
- Sort files in the file browser by name, date created or date modified from the More menu.

### Changed
- The queued badge on Home now shows how many syncs are waiting while you're offline.
- Offline messages now tell you clearly what happened and that it will sync when you're back online.

## [1.1.5] - 2026-12-10

### Changed
- Pending checkout messages now show in your own language in all 25 supported languages, instead of English.
- German text throughout the app has been refreshed with improved translations.

## [1.1.4] - 2026-11-21
### Added
- After you've synced on a few different days, GitSync.md may ask for a quick rating right in the app.
### Changed
- The app icon now matches GitSync.md on iPhone and iPad.
### Fixed
- Small fixes and improvements.

## [1.1.3] - 2026-11-16
### Added
- Stuck Git lock files can now be removed from the Git, Remote and Branches screens.
### Changed
- "Show hidden files" is now remembered across folders, so .obsidian and other dot-folders stay visible.
- Fetch now reports whether you're up to date, behind, or diverged.

## [1.1.2] - 2026-11-15
### Changed
- Improved layouts in landscape and with larger text, including the vault check and widget picker.
### Fixed
- Fixed dialogs and bottom controls overlapping Android navigation and status bars.

## [1.1.0] - 2026-11-03
### Added
- Check any repository for free: connection, write access, size, LFS and Obsidian folder.
### Changed
- GitSync.md is now free to download. Unlock once (no subscription) to clone, link or publish vaults.
- Already bought or already using GitSync.md? You stay unlocked. Tap Restore purchase if needed.
- New design matching the iOS app, in 25 languages.
