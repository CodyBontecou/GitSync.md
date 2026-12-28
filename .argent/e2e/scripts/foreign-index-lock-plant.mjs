// Plant a .git/index.lock as another Git client would leave it.
import fs from 'node:fs';
import { fixtureIndexLock } from './foreign-index-lock.mjs';

fs.writeFileSync(fixtureIndexLock(), 'held by another Git client\n', { flag: 'wx' });
console.log('planted foreign .git/index.lock');
