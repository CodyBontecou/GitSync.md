---
status: merged
covers: [pr#615]
tested: 3d4164ff636cdf7e694b0ef7ff4bf3bd3b8103a6
updated: 2026-12-31
---

# Vault settings crash

PR #615 merged as b1f8653b55a90eb8524b194d4d01bc4c5d50d795.

Opening Vault settings overflowed the iPhone's 1 MB main-thread stack in debug builds.

## Physical iPhone

iPhone 17 Pro, iOS 27.2.1, driven by Argent. Steps: open a vault, tap ⋯, tap Vault settings, wait for Save. No fixture launch arguments: they would replace the real vault list.

| Build | Result |
|---|---|
| `main` (955c6315), debug | Crashed 2 of 2 times, stack overflow on the main thread |
| `main` (955c6315), optimised | Opened 1 of 1 |
| With the fix, debug | Opened 2 of 2 |
| With the fix, optimised | Opened 1 of 1 |

The phone and stack-limit builds were made at 8537ee40. The tested commit only adds the new unit test to the test target.

## Simulator with a limited stack

iPhone 18 Pro, iOS 27.3. A normal simulator run hides this crash, because its main thread has a larger stack. Set the `stacksize` field of the app binary's `LC_MAIN` load command (0x100000 for 1 MB) in a build made with `ENABLE_DEBUG_DYLIB=NO`, then re-sign it ad hoc.

- `main`, debug: crashes at 1,024 KB, opens at 1,152 KB. Optimised: crashes at 800 KB, opens at 848 KB. Measured at 2b536efe, which has the same `SettingsView.swift`.
- With the fix, debug: opens at 768 KB, also with the fixture vault that shows a Git LFS section. At 704 KB the vault screen fails before Vault settings is reached.

## Tests

- `SettingsViewSizeTests` (new) fails without the fix: the view is 29,137 bytes, and the limit is 8,192.
- `SyncMDTests`: 812 run, 0 failures, 2 skipped (StoreKit purchases). Built without the asset catalog, because `actool` could not read the checkout on the test Mac.
- Passing e2e tests: `issue542-vault-menu-and-git-tools`, `issue542-commit-as-vault-author`, `issue550-lfs-endpoint-approval`.

## Not checked

Whether App Store users have hit this crash.
