// Issue #180: a lock with no journal entry must never be removed automatically.
import { fixtureGitDir, present } from './issue180-lock-fixture.mjs';

const gitDir = fixtureGitDir();
if (present(gitDir, ['HEAD.lock']).length !== 1) {
  console.error(`FAIL: the foreign HEAD.lock was removed from ${gitDir}`);
  process.exit(1);
}
console.log('foreign HEAD.lock still on disk');
