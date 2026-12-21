// The .git/index.lock the user removed must be gone from disk.
import fs from 'node:fs';
import { fixtureIndexLock } from './foreign-index-lock.mjs';

if (fs.existsSync(fixtureIndexLock())) throw new Error('.git/index.lock is still on disk');
console.log('.git/index.lock removed');
