// Issue #180: plant what a fast-forward killed mid-checkout leaves behind:
// HEAD.lock, refs/heads/main.lock and index.lock, each recorded in
// .git/gitsync-locks.json by an earlier run of the app (another session id).
import fs from 'node:fs';
import path from 'node:path';
import { fixtureGitDir, LOCKS, JOURNAL, journalEntry } from './issue180-lock-fixture.mjs';

const gitDir = fixtureGitDir();
const entries = LOCKS.map((name) => {
  const lock = path.join(gitDir, name);
  fs.writeFileSync(lock, 'interrupted\n', { flag: 'wx' });
  return journalEntry(gitDir, name, 'e2e-earlier-run');
});
fs.writeFileSync(path.join(gitDir, JOURNAL), JSON.stringify(entries));
console.log(`planted ${LOCKS.join(', ')} + ${JOURNAL} in ${gitDir}`);
