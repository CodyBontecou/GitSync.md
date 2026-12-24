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

## [1.1.7] - 2026-12-24

### Added
- The demo vault on the Home screen now has a "Use my own repo" card for when you're ready to switch to your own notes.

### Changed
- Corrected short labels that said the wrong thing, such as Private Key reading as Public key in French.
- Corrected longer messages and plurals that had the wrong meaning in 25 languages.
- Git terms and button names are now consistent within each language, so what a button does is clearer.

### Fixed
- Fixed garbled or cut-off labels in 13 languages, like the French Delete button and "SSH key".
- Repaired thousands of damaged translations that had stray characters, broken sentences or odd wording.
- Fixed button names like Push Current Branch, Pull All Repositories and Pull Repository that made no sense in several languages.
- Safety warnings, such as the ones for changed SSH host keys and for Pull All never committing or pushing, now read correctly in every language.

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
