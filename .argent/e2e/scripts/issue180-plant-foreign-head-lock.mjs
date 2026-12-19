// Issue #180: plant a HEAD.lock with no GitSync.md journal entry, as another
// Git client (or a sync from another device) would leave it.
import fs from 'node:fs';
import path from 'node:path';
import { fixtureGitDir, JOURNAL } from './issue180-lock-fixture.mjs';

const gitDir = fixtureGitDir();
fs.rmSync(path.join(gitDir, JOURNAL), { force: true });
fs.writeFileSync(path.join(gitDir, 'HEAD.lock'), 'held by another Git client\n', { flag: 'wx' });
console.log(`planted foreign ${path.join(gitDir, 'HEAD.lock')}`);
