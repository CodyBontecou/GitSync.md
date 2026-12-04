// Shared helper for foreign-index-lock-remove.yaml. The DEBUG app's
// -UITestGitToolsFixture seeding writes the fixture vault's path to the
// simulator's host-shared /tmp. Simulator only: refuses any other path.
import fs from 'node:fs';
import path from 'node:path';

export function fixtureIndexLock() {
  const worktree = fs.readFileSync('/tmp/syncmd-uitest-fixtures/git-tools-worktree-path', 'utf8').trim();
  if (!worktree.includes('/CoreSimulator/Devices/')) {
    throw new Error(`Refusing: ${worktree} is not inside a simulator container`);
  }
  return path.join(worktree, '.git', 'index.lock');
}
