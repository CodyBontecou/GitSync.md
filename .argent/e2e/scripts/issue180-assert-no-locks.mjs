// Issue #180: after a successful pull, no lock file or journal is left behind.
import { fixtureGitDir, LOCKS, JOURNAL, present } from './issue180-lock-fixture.mjs';

const gitDir = fixtureGitDir();
const left = present(gitDir, [...LOCKS, JOURNAL]);
if (left.length) {
  console.error(`FAIL: left behind in ${gitDir}: ${left.join(', ')}`);
  process.exit(1);
}
console.log('no lock files or journal left');
