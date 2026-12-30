// Shared helpers for the issue #180 e2e tests. The DEBUG app's
// -UITestGitToolsFixture seeding writes the fixture vault's path to the
// simulator's host-shared /tmp, so these scripts can reach its .git folder.
// Simulator only: never point them at a real device or vault.
import crypto from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

const SHARED = '/tmp/syncmd-uitest-fixtures';
const POINTER = 'git-tools-worktree-path';

/// Where the app wrote the pointer: the shared /tmp folder or, when another
/// macOS user owns that folder, the app container's own tmp (the same fallback
/// as UITestGitFixtures.rootPath). The newest one is the app just launched.
function pointerFile() {
  try {
    fs.accessSync(SHARED, fs.constants.W_OK);
    return path.join(SHARED, POINTER);
  } catch {
    const devices = path.join(os.homedir(), 'Library/Developer/CoreSimulator/Devices');
    const found = fs
      .globSync(`*/data/Containers/Data/Application/*/tmp/syncmd-uitest-fixtures/${POINTER}`, { cwd: devices })
      .map((f) => path.join(devices, f))
      .sort((a, b) => fs.statSync(b).mtimeMs - fs.statSync(a).mtimeMs);
    if (!found.length) throw new Error(`No fixture pointer in ${SHARED} or any simulator container`);
    return found[0];
  }
}

export function fixtureGitDir() {
  const worktree = fs.readFileSync(pointerFile(), 'utf8').trim();
  if (!worktree.includes('/CoreSimulator/Devices/')) {
    throw new Error(`Refusing: ${worktree} is not inside a simulator container`);
  }
  const gitDir = path.join(worktree, '.git');
  if (!fs.statSync(gitDir).isDirectory()) throw new Error(`No .git at ${gitDir}`);
  return gitDir;
}

export const LOCKS = ['HEAD.lock', 'refs/heads/main.lock', 'index.lock'];
export const JOURNAL = 'gitsync-locks.json';

/// The simulator app's install ID (GitOwnLockJournal.installID), from its
/// data container's Application Support folder. Created the way the app
/// creates it when the app hasn't written one yet; the app then reads it.
export function appInstallID(gitDir) {
  const marker = '/Documents/';
  const at = gitDir.indexOf(marker);
  if (at < 0) throw new Error(`No app Documents folder in ${gitDir}`);
  const support = path.join(gitDir.slice(0, at), 'Library', 'Application Support');
  const file = path.join(support, 'gitsync-lock-install-id');
  if (fs.existsSync(file)) {
    const existing = fs.readFileSync(file, 'utf8').trim();
    if (existing) return existing;
  }
  const created = crypto.randomUUID().toUpperCase();
  fs.mkdirSync(support, { recursive: true });
  fs.writeFileSync(file, created);
  return created;
}

/// Journal entry in the shape GitOwnLockJournal.Entry decodes. The path is
/// relative to the Git directory and the install ID is the simulator app's,
/// as the app writes them, so the entry counts as the app's own.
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
    installID: appInstallID(gitDir),
    recordedAt: Date.now() / 1000,
  };
}

export function present(gitDir, names) {
  return names.filter((n) => fs.existsSync(path.join(gitDir, n)));
}
