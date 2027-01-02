# GitSync.md

**Markdown notes synced with Git** — a native iOS & iPadOS app that turns any GitHub repository into a synced markdown vault.

<p align="center">
  <img src="screenshots/02-login.png" width="200" />
  <img src="screenshots/04-home-both-cloned.png" width="200" />
  <img src="screenshots/03-blog-cloned.png" width="200" />
</p>

## What It Does

GitSync.md clones GitHub repos directly to your iPhone or iPad using [libgit2](https://libgit2.org), giving you a real `.git` directory on the device filesystem. Edit markdown files with any app — [Obsidian](https://obsidian.md), ia Writer, or the built-in Files app — then pull and push changes back to GitHub.

**Key features** (full featureset baseline: [`docs/features/FEATURESET.md`](docs/features/FEATURESET.md)):

- **Real git** — Clone, fetch, pull (safe fast-forward or explicit rebase), commit, and push via libgit2. Real `.git` directories, verified pushes, no REST API workarounds, no proprietary sync.
- **Full Git toolkit** — Branches (create/switch/delete/merge, check out remote branches as tracking branches, ahead-behind tracking), three-way merge with a conflict center, revert, stash (apply/pop/drop, optional untracked), annotated & lightweight tags (create/delete/push), unified diffs with rename detection, paginated commit history + per-commit detail, per-file stage/unstage, discard file or all changes.
- **Conflict resolution** — Ours/theirs/manual strategies, side-by-side 3-way viewer, rename/rename and delete/modify handling, merge & rebase continue/abort.
- **Git LFS** — Automatic object hydration after clone/pull, pointer staging with auto-tracking prompts and `.gitattributes` management, LFS uploads before push, file locking with push guards, self-hosted LFS endpoints, and LFS-over-SSH via `git-lfs-authenticate`.
- **Any remote** — GitHub (OAuth or PAT), self-hosted HTTPS, git://, public repos, existing local repositories, and SSH remotes (Ed25519/ECDSA/RSA keys, per-repo credentials, TOFU host-key trust with fingerprint prompts, and a Trusted SSH hosts screen in Settings to review or forget saved hosts).
- **Multiple GitHub accounts** — Sign in with several accounts, switch between them, and keep repos scoped to the account that owns them.
- **Publish a local folder** — In Add Repository, choose Publish a Folder to review files, save an initial commit in place, and separately create/publish a public or private repository in your personal GitHub account. Visibility defaults to private, and saved progress preserves your choice through interrupted creation and push. The first scope supports local Files application Documents folders and regular files up to 10 MiB; cloud providers and LFS publication are gated. [Implementation and qualification notes](docs/folder-to-github-feasibility.md).
- **Try Demo mode** — Explore without an account: "Try Demo" on the setup screen loads a demo repository with sample notes and simulated git operations; exiting demo mode removes all demo data.
- **Multiple repos & storage** — Manage many repositories, each with its own branch, author identity, and custom save location (or app-managed storage); re-add previously cloned repos in one tap; scan GitSync.md storage or any Files folder to rediscover and reconnect existing clones in a batch; removing a repo keeps your files by default.
- **Built-in editor & files** — Syntax-highlighted editor (Swift, Markdown, JSON, YAML, JS/TS, Python, Bash, HTML, CSS; VSCode Dark+/Light+ themes), file browser with git status badges and sorting (name, created, modified), create/rename/delete files, and line-by-line diff viewing.
- **Edit anywhere** — Files live in the Files app; edit with Obsidian, ia Writer, or any editor, then sync from GitSync.md.
- **Obsidian & automation** — `syncmd://x-callback-url` API (pull/push/sync/status with `message` param and optional result callbacks) plus Apple Shortcuts intents ("Pull All Repositories", "Pull Repository", "Push Repository", "Sync Repository", "Sync All Repositories", "Get Repository Status", "Open Repository" — all but Open Repository are configured not to request a foreground app launch).
- **Obsidian Git connection preview** — The [GitSync.md Connect companion](obsidian-plugin/README.md) imports GitHub credentials after cloning through an encrypted vault handoff, with no second GitHub sign-in. Install and enable the companion and Obsidian Git in the vault once. Explicit reconnection renews credentials without recloning.
- **One-tap pull buttons** — A Home Screen widget ("Pull All Repositories") and an iOS 18 Control Center control ("Pull All") trigger an explicit pull-only pass across cloned repositories. They work independently of automatic Background Sync and never publish local changes.
- **Push Sync (optional)** — Opt in under Settings, or right after turning on Background Sync on iPhone: connect the GitSync.md GitHub App once per personal account or organization, and choose all or selected repositories—no per-repository webhook setup or shared secret. A GitHub push produces a visible notification that also asks iOS to wake GitSync.md and reconcile the matching branch when Background Sync and automatic pull are enabled; separately consented publishing keeps the normal safety gates. If iOS suppresses that best-effort attempt, tapping performs an explicit pull-only fallback. The [Cloudflare relay](push-worker/) stores repository names, verified GitHub installation/account identifiers, and APNs registration data, but never file contents, credentials, or local paths.
- **Private repo support** — Works with both public and private repositories.
- **Localization** — Catalogs cover 26 languages. Newly added Background Sync publishing and safety text currently falls back to English until the outstanding human translations recorded in `localization/reports/catalog-audit.json` are reviewed.
- **Diagnostics** — In-app debug log viewer (filter/share/copy), feedback email with diagnostics, and a privacy data-request flow.
- **Background Sync (included with the app)** — Attempts best-effort reconciliation whenever iOS grants background time. While Background Sync is enabled, **Pull remote changes** and **Commit and push local changes** are independent controls: use pull only, push only, both, or neither. Existing enabled installations migrate to pull on and publishing off. Automatic pulls are clean fast-forwards. Push-only mode still fetches and validates remote state but never updates the worktree; remote-ahead edits, divergence, auth/trust prompts, and branch mismatches stop for attention. Background Sync never rebases, merges, switches branches, resolves conflicts, recreates missing branches, overwrites concurrent work, or force-pushes. Foreground reconciliation runs one repository at a time; iOS-granted processing may batch up to three. Leaving the app does not cancel a pull that is already running: GitSync.md asks iOS for background time to finish it, and stops cleanly if that time runs out. Every scheduled run requests the next one, and short runs go first to the vaults that have waited longest. The Background Sync screen shows the last background run and its result, and warns when Background App Refresh is off or restricted or Low Power Mode is on. iOS decides if and when background runs happen, so the vault is not guaranteed to be current.

All existing manual Git operations, Shortcuts, callbacks, and local repository features are included with the one-time unlock (the app is free to download) and do not require Background Sync. iOS background-processing, remote-notification execution, and foreground activation are best effort, controlled by iOS, and not guaranteed or truly real time. Background Sync is included with the same one-time unlock (no subscription or separate Background Sync entitlement), and every reconciliation runs on-device through the app's libgit2 engine. Scheduled Background Sync requires no server and stores no Background Sync data remotely. The independently opted-in **Push Sync** acceleration path is the exception: its relay stores repository names, verified GitHub App installation/account identifiers, and APNs registration data, then receives GitHub push events to send a visible alert carrying a background wake request. Its read-only GitHub App permissions let GitHub deliver push events and let the relay verify organization-owner authority; the relay never uses them to fetch file contents. Repository contents, credentials, and local paths never reach the relay, and the authoritative fetch still goes directly from the device to the configured Git provider.

## How It Works

1. **Sign in** with GitHub (OAuth or Personal Access Token)
2. **Pick a repository** from your GitHub account (or add one manually)
3. **Clone** it to your device — files appear in the iOS Files app
4. **Edit** with any markdown editor
5. **Pull** to fetch remote changes, **Push** to commit and upload yours

Files live under `On My iPhone › GitSync.md` by default, or in a custom location you choose.

## Architecture

```
GitSync.md/
├── Sync.md/                    # iOS app source
│   ├── Sync_mdApp.swift        # App entry point (deep links, push registration refresh)
│   ├── SyncAppDelegate.swift  # APNs token delivery, background wake bridge, and notification routing
│   ├── ContentView.swift       # Root view router
│   ├── Models/
│   │   ├── AppState.swift      # Observable app state (repos, auth, sync orchestration)
│   │   ├── RepoConfig.swift    # Repository configuration model
│   │   ├── GitState.swift      # Git state persistence
│   │   ├── Git*Models.swift    # Branch/conflict/diff/history/merge/revert/stash/status/tag models
│   │   └── PremiumModels.swift # Background Sync global/per-repo policy models
│   ├── Views/                  # 21 SwiftUI screens (repo list, vault, git sheet,
│   │                           #  conflict editor, diff, file browser/editor, …)
│   │   └── BrutalDesignSystem.swift # Design system (colors, typography, components)
│   ├── Shortcuts/SyncShortcuts.swift # App Intents (pull / push / composed sync)
│   ├── Analytics/              # Anonymous setup counts (docs/analytics/app-milestones.md)
│   ├── CHANGELOG.md            # What's New changelog (source of the in-app sheet)
│   └── ReleaseNotes.swift      # Loads CHANGELOG.md for the What's New sheet
│   └── Services/
│       ├── LocalGitService.swift    # libgit2 wrapper (clone/fetch/pull/push/branches/merge/
│       │                            # rebase/revert/stash/tags/diff/history/status/conflicts)
│       ├── GitLFSService.swift      # Git LFS (hydration, clean/stage, batch API, locking)
│       ├── GitLFSCitadelSSHAuthenticator.swift # LFS-over-SSH (git-lfs-authenticate)
│       ├── GitLFSSSHHostKeyTrust.swift # SSH host-key TOFU trust store
│       ├── GitHubService.swift      # GitHub REST API client (user/repos/email)
│       ├── OAuthService.swift       # GitHub OAuth via ASWebAuthenticationSession
│       ├── KeychainService.swift    # Secure credential storage
│       ├── CallbackURLHandler.swift # x-callback-url handler (Obsidian integration)
│       ├── PremiumRuntime.swift     # Background Sync runtime (consents, scheduling, reconciliation)
│       ├── BackgroundProcessingScheduler.swift # Primary app-refresh + processing-fallback scheduling
│       ├── BackgroundSyncCoordinator.swift # Independently selected pull/push reconciliation and policies
│       ├── RepositoryPushRunner.swift # Conflict-safe stage/commit/push and composed sync
│       ├── RepositoryOperationCoordinator.swift # Per-repo operation serialization/deletion barrier
│       ├── PushSyncManager.swift    # Push Sync registration & relay client (opt-in notifications)
│       ├── GitHubAppLinkService.swift # Verified one-time GitHub App installation flow
│       ├── SyncRuntimeLocator.swift # App-process bridge for widget/Control Center/notification triggers
│       ├── SyntaxHighlighter.swift  # Editor syntax highlighting
│       ├── DebugLogger.swift        # In-app debug log
│       └── FeedbackHelper.swift     # Feedback & privacy-request email
├── SyncWidget/                 # Widget extension: Home Screen "Pull All" widget + iOS 18 Control Center control
├── SharedSources/
│   └── PullAllControlIntent.swift # App Intent shared by app + widget (executes in the app process)
├── Packages/
│   └── Clibgit2/               # Swift package wrapping the libgit2 C library
├── oauth-server/               # Vercel serverless functions for GitHub OAuth
│   └── api/auth/               # Login & callback endpoints
├── worker/                     # Cloudflare Workers
│   ├── onboarding-analytics/   # Retired onboarding funnel ingestion (D1); old app versions only
│   └── src/                    # Legacy paid-unlock receipt verifier (dormant)
├── push-worker/                # Optional relay: GitHub App webhook → alert + best-effort APNs wake
│   └── src/                    # device/App linking, indexed routing, HMAC verification, APNs provider
├── site/ + site-router/        # Marketing site + campaign shortlink router
├── scripts/                    # libgit2 build, localization pipeline, marketing capture, pricing
└── libgit2.xcframework/        # Pre-built libgit2 (libssh2 + OpenSSL) for iOS
```

### Git Implementation

All git operations use **libgit2** directly via C interop — no shelling out, no REST API tree manipulation. The `LocalGitService` provides:

- **Clone** — `git_clone` with HTTPS/PAT and SSH-key credential callbacks, plus Git LFS hydration
- **Pull** — Fetch + classification (up-to-date / fast-forward / blocked / diverged), then safe fast-forward (dirty-tree and branch/OID revalidation under ref-transaction locks) or explicit pull-with-rebase
- **Commit & Push** — Commits the staged index only; pushes are verified against the remote advertisement (per-ref rejection and silent-failure detection)
- **Branches / Merge / Rebase / Revert** — Create/switch/delete branches, check out remote-only branches as local tracking branches, three-way merge with conflict sessions, rebase continue/abort, commit revert
- **Stash / Tags / Diff / History** — Stash save/apply/pop/drop; annotated & lightweight tags with verified tag push; unified diff with rename detection; paginated history + commit detail
- **Status** — Staged/unstaged/untracked/conflicted entries with NFC/NFD Unicode handling

This produces a standard `.git` directory, making repos compatible with other git tools like the [Obsidian Git](https://github.com/Vinzent03/obsidian-git) plugin.

### Git LFS

Repositories using [Git LFS](https://git-lfs.com) are supported end-to-end:

- **Automatic hydration** — LFS objects are downloaded (batch API, SHA-256 + size verified) and checked out after clone, pull, and rebase; only changed paths are re-fetched after updates.
- **Pointer staging** — real files stay in your working copy; LFS pointers are what get committed. When you stage a large binary (known media extensions or files over 10 MiB), GitSync.md offers to track it with LFS and adds the matching rule to `.gitattributes` (you confirm first; nothing is auto-tracked silently), or to keep it in regular Git with an exact `-filter` rule. Exact rules older versions wrote for paths with spaces, which Git can't read, still count and are repaired with the next commit of such a file.
- **Large files screen** — lists changed files that still need a choice and tracks them with LFS by exact path or by extension, or keeps them in regular Git. It also downloads missing LFS contents, with progress and cancel.
- **Push integration** — LFS objects upload before the git push, other users' locks on files you changed block the push (with file + owner listed), and non-LFS blobs over 10 MiB are blocked with a clear error before they hit your remote. Files you chose to keep in regular Git are allowed up to 100 MiB.
- **Locking** — LFS file locking (create/list/unlock/verify) works on servers that support it and degrades silently on servers that don't. You can force-release someone else's lock after confirming it.
- **Endpoints** — GitHub LFS, `lfs.url`/`.lfsconfig` configuration, and self-hosted servers are supported. SSH remotes authenticate via `git-lfs-authenticate` with the same host-key trust flow as git-over-SSH.

Limitations: new rules are written to the root `.gitattributes` only (rules in subfolders and `.git/info/attributes` are respected), hydration is not partial-clone (it sweeps after clone/pull), and only the `origin` remote's LFS endpoint is resolved.

### x-callback-url API

External triggers — a tapped link in an Obsidian note, an iOS Shortcut, or any URL launcher — can run sync operations via URL scheme:

```
syncmd://x-callback-url/<action>?repo=<folder-name>[&message=<commit-message>]&x-success=<url>&x-error=<url>
```

Parameters: `repo` (required, vault folder name), `message` (optional, commit message for `push`/`sync`; default "Update from GitSync.md"), `x-success`/`x-error` (callback URLs; errors fall back to `x-success` when `x-error` is absent).

| Action   | Description | x-success response params |
|----------|-------------|---------------------------|
| `pull`   | Fetch and fast-forward | `sha`, `updated` (true/false) |
| `push`   | Stage all, commit, and push | `sha` (commit SHA) |
| `sync`   | Pull then push | `pull_updated`, `sha`, `push_skipped` ("true" when nothing to push — not an error) |
| `status` | Read repository state | `branch`, `sha`, `changes` (count) |

All success callbacks also receive `action=…&status=ok`; error callbacks receive `action=…&status=error&message=<localized error>`. Errors preserve completed-work metadata when applicable: an updated pull that later needs attention includes `sha` and `updated=true`, a saved-but-unpublished commit includes `sha` and `commit_saved=true`, and sync errors include `pull_updated`. Push staging tolerates external-editor rename/copy+delete timing by retrying staging passes before committing.

On Android, `sync-all` pulls every vault, commits its local changes with `message`, then pushes:

```
syncmd://x-callback-url/sync-all[?message=<commit-message>&x-success=<url>&x-error=<url>]
```

It takes no `repo`. Both callbacks receive only the counts `synced`, `unchanged` and `attention`; a vault that needs attention (such as one with conflicts) is skipped while the others continue, and makes the reply an error. The link opens a review and runs nothing until you allow it. To run without asking each time, create an authorized link or approve the launcher shortcut in Settings → Widget & launcher shortcuts → Sync all.

### Shortcuts / App Intents

For automations that should not request an app switch (e.g. "When Obsidian closes → push"), use the native intents instead of the URL scheme. When iOS runs them, they return results to Shortcuts:

| Intent | Behavior | Output |
|--------|----------|--------|
| Pull All Repositories | Fetch and fast-forward every cloned repository | Dialog summary |
| Pull Repository | Fetch and fast-forward one repository | Dialog summary |
| Push Repository | Stage all changes, commit, and push one repository | `status` (`pushed`/`noChanges`), `commitSHA`, `message` |
| Sync Repository | Pull, then stage/commit/push (blocked pulls never push) | `status` (`pushed`/`noChanges`/`blocked`), `commitSHA`, `message` |
| Sync All Repositories | Pull every cloned repository, then commit and push local edits; stops safely on conflicts | Dialog summary |
| Get Repository Status | Report changed files and commits to push or pull, without the network | Dialog and text value |
| Open Repository | Open one repository in the app | None |

All except Open Repository (which brings GitSync.md to the foreground) are configured not to, but iOS can delay or suppress Personal Automations. Push/Sync/Sync All safety stops such as divergence return `blocked`, and nothing-to-push returns `noChanges`; missing repositories, authentication/trust prompts, and hard operation failures throw so Shortcuts can branch on them. Push staging matches the x-callback-url path (rename/copy+delete tolerant).

## Building

### Requirements

- **Xcode 16+**
- **iOS 17.0+** deployment target
- macOS with Apple Silicon (or Intel with Rosetta)

### Steps

1. Clone the repo:
   ```bash
   git clone https://github.com/CodyBontecou/GitSync.md.git
   cd GitSync.md
   ```

2. Open in Xcode:
   ```bash
   open Sync.md.xcodeproj
   ```

3. Select your target device or simulator and build (`⌘B`).

The pre-built `libgit2.xcframework` is included in the repo so no additional dependency setup is needed.

## Testing

Run the unit XCTest gate locally with:

```bash
xcodebuild test \
  -project Sync.md.xcodeproj \
  -scheme Sync.md \
  -destination 'platform=iOS Simulator,name=iPhone 17' \
  -only-testing:SyncMDTests \
  -parallel-testing-enabled NO
```

If your machine does not have an `iPhone 17` simulator, replace the destination with any available iPhone simulator from `xcrun simctl list devices available`.

The local git tests create isolated temporary repositories via `FileManager.default.temporaryDirectory` and clean them up with `defer`. Fixture setup should use local-only commits (`commitLocalFixtureChanges` in `SyncMDTests`) unless the test is explicitly exercising push behavior; this avoids depending on expected push failures from repositories without an `origin` remote.

The same unit gate runs in GitHub Actions via `.github/workflows/xctest.yml` on pull requests and pushes to `main`. Repeatable no-secret Background Sync configuration, simulator, LLDB, local Git fixture, persisted-log, and Release artifact checks are documented in [`docs/background-sync-validation.md`](docs/background-sync-validation.md) and implemented under [`scripts/background-sync/`](scripts/background-sync/).

### OAuth Server (Optional)

The `oauth-server/` directory contains Vercel serverless functions that handle the GitHub OAuth flow. If you want to use OAuth sign-in (instead of a PAT), you'll need to:

1. Create a [GitHub OAuth App](https://github.com/settings/developers)
2. Deploy the oauth-server to Vercel
3. Set `GITHUB_CLIENT_ID` and `GITHUB_CLIENT_SECRET` as environment variables
4. Update the `serverURL` in `OAuthService.swift`

Using a **Personal Access Token** works without any server setup — just paste a token with `repo` scope.

### Background Sync architecture (on-device reconciliation)

Scheduled Background Sync has no required server component. There are no subscriptions or Background Sync entitlements to verify — it is included with the one-time unlock — and production explicitly injects `SystemPremiumBackgroundProcessingScheduler` into `PremiumRuntime`. `BGAppRefreshTask` (`com.bontecou.Sync-md.background-refresh`) is the primary closed-app opportunity; `BGProcessingTask` (`com.bontecou.Sync-md.background-sync`) is the longer fallback. Both are discretionary, and foreground activation is another reconciliation trigger. Every pull/push runs through the same on-device libgit2 engine used by manual Git. The optional [`push-worker/`](push-worker/) adds GitHub App webhook acceleration without per-repository setup: its visible APNs alert includes `content-available: 1`, allowing iOS to launch a bounded, branch-targeted reconciliation without presenting the app when Background Sync and automatic pull are enabled. The alert remains the explicit tap fallback because iOS can suppress remote-notification execution. This optional path is why the app includes the APNs entitlement and `remote-notification` background mode; Background Sync still works without it.

## Contributing

Contributions are welcome! Feel free to open issues or submit pull requests.

Some areas where help would be appreciated (see [known non-features](docs/features/FEATURESET.md#known-non-features-documented-gaps) for the full list):

- Force-push support
- Branch rename
- Remote-branch checkout
- Cherry-pick initiation
- Submodule & worktree support
- Fetch pruning of deleted remote branches
- In-editor search, line numbers, and keyboard accessory toolbar
- Dedicated iPad split-view layouts
- Additional safe, user-controlled Background Sync diagnostics
- macOS support

### Editor Setup

If you use a SourceKit-LSP-based editor (Neovim, VS Code + Swift extension, Helix, Zed), generate a `buildServer.json` once so the LSP can resolve cross-file symbols:

```bash
brew install xcode-build-server
xcode-build-server config -project Sync.md.xcodeproj -scheme Sync.md
```

The generated `buildServer.json` is gitignored. Build in Xcode once afterwards so the LSP picks up the compiler index.

## Support GitSync.md

GitSync.md is open source. If it's useful to you, you can support its development through [GitHub Sponsors](https://github.com/sponsors/CodyBontecou) or [Ko-fi](https://ko-fi.com/codybontecou).

## License

[MIT](LICENSE) — Cody Bontecou
