// Shared helpers for the issue #180 e2e tests. The DEBUG app's
// -UITestGitToolsFixture seeding writes the fixture vault's path to the
// simulator's host-shared /tmp, so these scripts can reach its .git folder.
// Simulator only: never point them at a real device or vault.
import fs from 'node:fs';
import path from 'node:path';

const POINTER = '/tmp/syncmd-uitest-fixtures/git-tools-worktree-path';

export function fixtureGitDir() {
  const worktree = fs.readFileSync(POINTER, 'utf8').trim();
  if (!worktree.includes('/CoreSimulator/Devices/')) {
    throw new Error(`Refusing: ${worktree} is not inside a simulator container`);
  }
  const gitDir = path.join(worktree, '.git');
  if (!fs.statSync(gitDir).isDirectory()) throw new Error(`No .git at ${gitDir}`);
  return gitDir;
}

export const LOCKS = ['HEAD.lock', 'refs/heads/main.lock', 'index.lock'];
export const JOURNAL = 'gitsync-locks.json';

/// Journal entry in the shape GitOwnLockJournal.Entry decodes. The path is
/// relative to the Git directory, as the app writes it. No installID: like an
/// entry from an earlier build, it counts as the simulator app's own.
export function journalEntry(gitDir, name, session) {
  const s = fs.lstatSync(path.join(gitDir, name), { bigint: true });
  return {
    session,
    pid: 1,
    path: name,
    device: Number(s.dev),
    inode: Number(s.ino),
    birthSeconds: Number(s.birthtimeNs / 1_000_000_000n),
    birthNanoseconds: Number(s.birthtimeNs % 1_000_000_000n),
  };
}

export function present(gitDir, names) {
  return names.filter((n) => fs.existsSync(path.join(gitDir, n)));
}
