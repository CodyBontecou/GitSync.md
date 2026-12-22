---
status: merged
covers: [pr#472, issue#324]
tested: 60dd6fa97b8e99eb0162982487d8261a233b80fe
updated: 2026-12-22
---

# SSH host-key trust prompt after Check & clone

Merged in 21f63484c9ca5c65e4ee756906b9c18e6d9ad32e (#472).

A user reported (via #324 and email) that after paying for Full Access the clone failed with an SSH key message that "flashes by" and no way to accept the fingerprint.

## Reproduction (on `main`)

- **Setup:** iPhone 18 Pro simulator, iOS 27.3 (the reporter's iOS), DEBUG build. A real local sshd (`scripts/e2e/ssh-test-server.sh`) presents a host key the app has never seen.
- **Flow:** the add-repo flow with `-UITestFullAccess unlocked` (the state right after paying), then Check & clone.
- **Result:** the vault check passes and the clone reaches the host-key check. sshd logs the client disconnecting before auth, but no "Trust SSH Host?" prompt appears. The app returns home with the vault "Not cloned" (`main-no-prompt-after-check-and-clone.png`).
- **Retries:** Clone Repository from the vault screen shows "SSH host key needs trust" for a moment, then nothing. After a force-quit the prompt appears normally.

## Result with PR #472

See `e2e-results.txt`:

- All four SSH trust e2e tests pass two consecutive rounds.
- Both new tests fail on `main`'s app code at the prompt step.
- The two #324 tests fail on `main` at a stale coordinate tap and pass with their new id selectors.
- The 21 SSH host-key unit tests pass.

## Replay

```sh
scripts/e2e/ssh-test-server.sh start
argent e2e run ssh-trust-prompt-after-addrepo-clone --platform ios --device <sim> --var REMOTE_URL="$(scripts/e2e/ssh-test-server.sh url)"
argent e2e run ssh-trust-accept-clones-after-addrepo --platform ios --device <sim> --var REMOTE_URL="$(scripts/e2e/ssh-test-server.sh url)"
argent e2e run issue324-trusted-ssh-hosts-settings --platform ios --device <sim>
argent e2e run issue324-ssh-clone-host-key-prompt --platform ios --device <sim>
scripts/e2e/ssh-test-server.sh stop
```
