# Changelog

What's new in GitSync.md for iPhone and iPad. The app shows these entries in its What's New sheet,
so write one line of plain text per change. Format: Keep a Changelog, sections Added / Changed / Fixed.
Optional media goes on an indented line under its bullet: `![alt](file.mp4 "video aspect=16:9 duration=0:06")`.

Versions are the app's MARKETING_VERSION. There is no Unreleased section: write notes for the next
release straight under `## [X.Y.Z]`. The app shows a version only once it runs that version or newer,
so notes can land before the release. The date (`## [X.Y.Z] - YYYY-MM-DD`) is optional; add it when
convenient. CI (scripts/check_changelog_versions.py) requires an entry for the current version.

## [3.0.10] - 2027-01-01

### Added
- On Android, you can now set Wi-Fi only and Only while charging for each vault's Background Sync.
- On Android, you can now delete a folder and everything in it, after a confirmation that shows how many items it holds.
- On Android, Background Sync now tells you when Battery Saver, Data Saver or a background restriction is holding it back, with a button to the right settings.
- If the Android app crashes during an automatic sync, it now pauses automatic sync, tells you the next time you open it, and lets you resume with a tap.

### Fixed
- File history on iPhone and iPad now lists the individual commits that came in through a merge.
- On Android, choosing Git LFS or regular Git for a file now works when its name contains spaces.
- Garbled characters in some Turkish and Tamil text on iPhone and iPad are gone.

## [3.0.9] - 2026-12-30

### Added
- On iPhone and iPad, touch and hold a folder and choose History to see every commit that changed something inside it.
- On Android, connecting Obsidian now asks you to confirm the vault, repository and account before anything is set up.

### Changed
- Signing in with GitHub now has stronger protection, with extra checks that the sign-in you finish is the one you started.
- History on iPhone and iPad now goes further back, showing up to 200 commits instead of 50.
- If a push fails after a merge on iPhone or iPad, the message now tells you your merge is saved on your device and what to do next.

### Fixed
- On Android, Push Sync messages now reach the current version of the app.

## [3.0.8] - 2026-12-23

### Added
- On Android, you can now commit, push, pull and sync while offline, and GitSync.md finishes the job when your connection returns, even if the app is closed.
- On Android, you can undo a commit you made offline right from its confirmation message.
- On Android, you can now sort the file browser by date created or date modified.
- Reset a branch to any earlier commit, and choose whether to keep or discard the changes made since.
- When your branch and the remote have gone separate ways, you can reset yours to match the remote.
- On iPhone and iPad, you can now create a note from the templates in your vault's own templates folder.
- On Android, the demo vault's Home screen now has a "Use my own repo" card, so you can switch to your own notes when you're ready.
- On Android, tap Undo right after pushing a single commit to reverse it, as long as it can be undone without conflicts.
- On Android, you can undo a commit you just made offline and keep your changes ready to commit again.
- After pushing several commits at once on Android, tap View to jump straight to them in History.
- Background Sync settings now warn you when Background App Refresh is off or Low Power Mode is on, and show how the last background run went.
- If a pull ends unexpectedly, the debug log now shows which step it had reached the next time you open the app.

### Changed
- On Android, the built-in Idea and Today notes now follow the same format as on iPhone and iPad.
- Suggested commit messages on Android, including those for auto-commits in split view, now match the ones you get on iPhone and iPad.
- When you resolve a conflict, the Resolve button now shows a spinner and “Resolving…” so you know it's working.
- The conflict screen's buttons and editor are locked while a resolution runs, so you can't start it twice by accident.
- If a conflict can't be resolved, your choices stay on screen so you can try again.
- VoiceOver now announces when a conflict is being resolved.
- A sync that's already running can now keep going when you leave the app, for as long as iOS allows.
- Short background syncs now start with the vaults that have waited the longest.
- Finishing a merge now brings in the latest remote changes before pushing, and your resolved merge stays saved on your device if the push fails.
- Pulling large files stored with Git LFS now uses much less memory.
- You can now open the debug log right from an error message or the Git tab.
- Passwords, tokens and private keys are now removed from the debug log before you view, copy or share it.
- "Commit as" in the Git tab now opens a small sheet for just that vault's author name and email.
- Menus are clearer, with "Vault settings" labelled as such and Git Tools now found under Advanced in the Git tab.
- Your saved sign-in is no longer sent to a Git LFS server that doesn't match your repository's, and you choose which other servers to approve.
- Connecting Obsidian now asks for your OK first, showing you which vault and repository are involved.

### Fixed
- You can now commit a merge without pushing it, because the "Push right after" switch works during merges too.

## [3.0.7] - 2026-12-16

### Fixed
- Large Git LFS files now download in the background and pick up where they left off if sync is interrupted, instead of starting over and getting stuck. The sync sheet shows their download progress.
- Background checks no longer start while a large repository is still cloning, so they can't leave a stuck lock behind.
- If a clone fails, the app no longer acts as if the clone is still running, so you can try again cleanly.

## [3.0.6] - 2026-12-05

### Added
- Sort your files by name, date created or date modified, in ascending or descending order, from the new sort menu in the file list.

### Changed
- Your sort choice is saved between launches, and the iPad file sidebar uses it too.
- Update vulnerable dependencies in oauth-server/package-lock.json

## [3.0.5]
### Added
- Check out a branch that exists only on the remote as a local branch that tracks it.
- Trying the demo vault? A card on Home takes you to connecting your own repo.
### Changed
- If GitHub sign-in doesn't finish, the welcome screen shows why and lets you try again or use a personal access token.
- Finding clones on this iPhone and setting up a folder to publish are free to try. The unlock is asked for only when you add the vault.
- What's New is now a plain list of changes.
### Fixed
- Live Activities no longer pile up on the Lock Screen. GitSync.md ends each one when its sync finishes and clears any left over when you open the app.
- When iOS stops a sync because its background time ran out, GitSync.md now finishes cleaning up first, so Git lock files and the Live Activity aren't left behind.

## [3.0.4] - 2026-11-30
### Added
- Stop tracking a single file, a folder or Obsidian's workspace files, so device-specific files no longer conflict between devices.
### Changed
- Improved German translation and clearer wording when publishing.
### Fixed
- Fixes Pull and Sync failing with "Lock HEAD for fast-forward: failed to lock file". GitSync.md now cleans up lock files it left behind, and if another app's lock file is in the way, the error names it.
- Fixes a pull that left old versions of your notes in place when updating the files was interrupted. GitSync.md now finishes it.
- When another device stops tracking a file you edited, Pull keeps your local copy instead of getting stuck.

## [3.0.3] - 2026-11-22
### Fixed
- Fixes a crash when pulling a vault that isn't on a branch (detached HEAD). Pull now explains how to fix it instead.
- If GitSync.md ever closes during automatic sync, the next launch pauses automatic sync and asks what to do, so it can't crash again on every launch.

## [3.0.2] - 2026-11-21
### Changed
- If GitSync.md can't confirm where a clone should go, it now tells you exactly how to fix it.
- Author name and email now fill in from your GitHub account, using your private no-reply address if your email is hidden.
### Fixed
- Cloning into another app's folder, such as Obsidian, no longer fails with "outside this vault's location".

## [3.0.1] - 2026-11-16
### Added
- Show hidden files such as .obsidian with the new eye toggle in the file browser.
### Changed
- Fetch now tells you whether you're up to date, have new commits to pull, or have diverged.
### Fixed
- If a vault's folder moves, GitSync.md now follows it instead of showing "Not cloned", and it never deletes an intact working copy.
- A leftover Git lock file no longer blocks syncing: GitSync.md spots it and lets you remove it safely.

## [3.0] - 2026-11-06
### Added
- A sync rail on every vault shows at a glance what's pending, syncing, paused or up to date.
- See what changed before you commit: pick files, read the diff, and use a suggested commit message.
- Undo a push you didn't mean to make.
- Commit offline: changes queue up and push when you're back online.
- File history, Markdown preview and a new-file sheet in the vault.
- iPad gets a workspace layout with your vaults and files side by side.
- New Home Screen widgets show each vault's status, a Live Activity follows a sync in progress, and a Control Center toggle turns Background Sync on or off.
- New Shortcuts: Sync All, check a vault's status, or open a vault.
- Generate an SSH key on your iPhone or iPad to add a vault from any Git server.
### Changed
- GitSync.md 3.0 is a complete redesign. Every screen is new, built around one idea: always know whether your notes are in sync.
- Merge conflicts are easier: step through each conflicted file, read both sides next to each other, and keep mine, theirs or both.
- The new design is translated into every language GitSync.md supports.
### Fixed
- Publishing a folder now skips .DS_Store and other system files.

## [2.5.1] - 2026-07-01
### Added
- GitSync.md now supports self-hosted Forgejo and Git servers that only expose SSH remotes.
- Ed25519, ECDSA, and RSA private keys are supported for clone, pull, and push.
- Unknown SSH hosts show a fingerprint prompt, and changed host keys are blocked until you review them.
- GitSync.md can now remember multiple GitHub sign-ins and keep each account's token separate.
- For repositories managed by GitSync.md, Settings now offers a separate Delete Local Files action with a clear confirmation path.
### Changed
- Repositories are linked to the GitHub account that added them, so switching accounts shows the matching repo list and uses the right credentials.
- GitHub sign-in now uses a private browser session so logging out and back in does not silently reuse the wrong browser account.
- Removing a repository from GitSync.md now keeps the files on your device, so folders shared with other apps stay safe.
- Repositories opened from existing Files folders are unlinked from GitSync.md without removing the original folder.

## [2.4.7] - 2026-06-26
### Added
- When your local commits and remote changes both move forward, GitSync.md can now replay your local commits on top of the latest remote branch (pull with rebase).
- If a rebase hits conflicts, use the Conflict Center to choose a side or edit the result, then continue or abort the rebase.
- After a successful rebase, Push Current Branch sends your rewritten local commits to the remote without needing a new commit.

## [2.4.5] - 2026-06-07
### Added
- Run Pull All Repositories or Pull Repository from the Shortcuts app to fetch and fast-forward your vaults without opening the Git controls.
- Create a Personal Automation for when GitSync.md opens, then run Pull All Repositories to keep your notes fresh automatically.
### Changed
- GitSync.md now catches missing Author Name or Author Email before Commit & Push tries to create a commit.
- If your repository needs Git author identity, you'll see exactly what to set in repository settings.

## [2.4.1] - 2026-05-28
### Added
- Delete previously cloned repositories: remove old on-device repository copies directly from the app.
  ![Removing a previously cloned repository from the Previously Cloned list](previously-cloned-delete-mobile-optimized.mp4 "video collapsed aspect=16:9 duration=0:06")
- Free up device storage: clean up local files without affecting the repository on GitHub.
