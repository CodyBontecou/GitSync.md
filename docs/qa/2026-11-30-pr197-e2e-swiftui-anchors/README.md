---
status: active
covers: [pr#197]
tested: e1c8d9b27cba73c4622406c48df9123e09719080
updated: 2026-12-19
---

# SwiftUI controls tappable by id in Argent e2e tests (PR #197)

Argent's iOS simulator runner resolves `tap: { id: … }` and `scroll-to` against UIViews, and SwiftUI controls aren't UIViews, so tests tapped fixed screen points. PR #197 adds `.e2eIdentifier(_:)`, which in DEBUG builds puts a hidden UIKit anchor with the control's id behind it.

## How it was found

On 2026-11-30, `issue180-foreign-head-lock` (PR #184) missed its coordinate tap on Remove Lock in 5 runs in a row: the button sat at a different height each run. `native-full-hierarchy` on the vault screen showed only UIKit containers and one `_UIHostingView`, with no views for the SwiftUI buttons. A scratch test with `tap: { id: home.vault.git-tools-fixture }` failed at its first selector.

## Results

All ran on the iPhone 18 Pro pool simulator (iOS 27.2) with a Debug build of `e1c8d9b2`.

| Check | Result |
| --- | --- |
| `argent e2e run foreign-index-lock-remove --platform ios --device <sim>` | PASS 20/20, 2 consecutive runs (`e2e-foreign-index-lock-remove-2.txt` is the second) |
| `argent e2e run issue130-finish-stale-pull --platform ios --device <sim>` | PASS 14/14, 2 consecutive runs, 1 warning (`e2e-issue130-finish-stale-pull-2.txt`) |
| Full `SyncMDTests` | 618 tests, 0 failures (`ios-unit-tests.txt`) |
| Release build | builds; the anchor is compiled out |
| `describe` on the vault screen | each anchored control listed once, as a button with its id: the anchor stays out of the accessibility tree |

- **Taps:** all by id or UIKit alert text. Neither test has a coordinate tap left.
- **Lessons from the scratch version** (now in the test): the Git tab's lock card loads after the tab switch, so the test waits for it to exist before `scroll-to`. A tap while the confirmation is still presenting is swallowed, so the test waits for idle first. The confirmation is a UIKit alert whose container carries its title, so `within: { text: <title> }` keeps the tap off the card's own Remove Lock.
- **issue130 warning:** the pull banner's progress spinner was still moving during the existing idle wait before Finish Update. The test was not changed there.

## Not covered

- SwiftUI text still has to be checked with raw `tool: await-ui-element` (accessibility tree); the anchor only covers controls that get `.e2eIdentifier`.
- No physical iPhone run: both tests use the `-UITestGitToolsFixture` launch argument, which replaces the vault list. On a physical iPhone the runner reads the accessibility tree anyway (per Argent's docs), so the anchor isn't needed there.
- Not converted yet: `issue180-*` (waits on #184), `issue111-*` and `qa-pull-*`.

## After merging main (2026-12-19)

`tested` above is the pre-merge head; the Argent e2e runs were not repeated. After merging main (`3aa3bd1`), the Debug build and full `SyncMDTests` pass on the job simulator: 720 tests, 0 failures.
