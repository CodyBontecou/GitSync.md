import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import test from 'node:test';
import vm from 'node:vm';

const root = new URL('../../', import.meta.url);
const html = await readFile(new URL('site/tools/github-size-limit-checker.html', root), 'utf8');
const script = html.match(/<script>\n([\s\S]*?)<\/script>/)[1];
const context = vm.createContext({});
vm.runInContext(`${script};this.S = SizeCheck;`, context);
const S = context.S;
const MiB = 1048576;
const run = (files, opts) => JSON.parse(JSON.stringify(S.analyze(files, opts)));

test('page has no network, storage or external script use', () => {
  assert.doesNotMatch(script, /fetch\s*\(|XMLHttpRequest|localStorage|sessionStorage|indexedDB|document\.cookie|sendBeacon|WebSocket/);
  assert.doesNotMatch(html, /<script[^>]+src=/);
});

test('thresholds are byte-exact MiB cutoffs ("larger than")', () => {
  const lvl = (n) => S.level(n, 2 * 1024 * MiB);
  assert.equal(lvl(25 * MiB), 'ok');
  assert.equal(lvl(25 * MiB + 1), 'browser');
  assert.equal(lvl(50 * MiB), 'browser');
  assert.equal(lvl(50 * MiB + 1), 'warn');
  assert.equal(lvl(100 * MiB), 'warn');
  assert.equal(lvl(100 * MiB + 1), 'blocked');
  assert.equal(S.LIMITS.block, 104857600);
  assert.equal(S.LIMITS.warn, 52428800);
  assert.equal(S.LIMITS.browser, 26214400);
});

test('sample data: blocked video, warned PDF, wide directory, matching fixes', () => {
  const r = run(S.sample(), { plan: 'free' });
  const byPath = Object.fromEntries(r.flagged.map((f) => [f.path, f.level]));
  assert.equal(byPath['Attachments/Recordings/lecture-2026-03.mp4'], 'blocked');
  assert.equal(byPath['Attachments/Papers/survey-report.pdf'], 'warn');
  assert.equal(byPath['Attachments/Papers/slides.pdf'], 'browser');
  assert.deepEqual(r.wide, [{ path: 'Attachments/Scans', entries: 3200 }]);
  assert.deepEqual(r.gitattributes, ['*.mp4 filter=lfs diff=lfs merge=lfs -text', '*.pdf filter=lfs diff=lfs merge=lfs -text']);
  assert.deepEqual(r.gitignore, ['/Attachments/Recordings/lecture-2026-03.mp4']);
  assert.equal(r.skipped.git, 1);
  assert.equal(r.flagged[0].path, 'Attachments/Recordings/lecture-2026-03.mp4');
  assert.deepEqual(run(S.sample(), { plan: 'free' }), run(S.sample(), { plan: 'free' }));
});

test('.git is never counted; .obsidian and .trash skip only when asked', () => {
  const files = [
    { path: '.git/big.pack', size: 500 * MiB }, { path: 'sub/.git/x', size: 5 },
    { path: '.obsidian/plugins/a.js', size: 10 }, { path: '.trash/old.md', size: 20 }, { path: 'a.md', size: 1 },
  ];
  const all = run(files);
  assert.equal(all.count, 3); assert.equal(all.total, 31); assert.equal(all.skipped.git, 2);
  const skip = run(files, { skipObsidian: true, skipTrash: true });
  assert.equal(skip.count, 1); assert.equal(skip.skipped.obsidian, 1); assert.equal(skip.skipped.trash, 1);
});

test('repository status against 1 GB and 5 GB', () => {
  const GiB = 1024 * MiB;
  assert.equal(run([{ path: 'a', size: GiB }]).status, 'within');
  assert.equal(run([{ path: 'a', size: GiB + 1 }]).status, 'over-recommended');
  assert.equal(run([{ path: 'a', size: 5 * GiB }]).status, 'over-recommended');
  assert.equal(run([{ path: 'a', size: 5 * GiB + 1 }]).status, 'over-strong');
});

test('LFS plan maximum: too large files are not offered LFS lines', () => {
  const GiB = 1024 * MiB;
  const files = [{ path: 'huge.bin', size: 3 * GiB }];
  const free = run(files, { plan: 'free' });
  assert.equal(free.flagged[0].level, 'lfs-max');
  assert.deepEqual(free.gitattributes, []);
  assert.deepEqual(free.gitignore, ['/huge.bin']);
  const team = run(files, { plan: 'team' });
  assert.equal(team.flagged[0].level, 'blocked');
  assert.deepEqual(team.gitattributes, ['*.bin filter=lfs diff=lfs merge=lfs -text']);
});

test('extensionless files get exact paths; special characters are escaped', () => {
  const r = run([{ path: 'data/My Dump', size: 120 * MiB }, { path: '[x]/a b.mov', size: 60 * MiB }]);
  assert.deepEqual(r.gitattributes, ['/data/My[[:space:]]Dump filter=lfs diff=lfs merge=lfs -text', '*.mov filter=lfs diff=lfs merge=lfs -text']);
  assert.deepEqual(r.gitignore, ['/data/My Dump']);
});

test('directory width counts files and subdirectories; depth over 50 is flagged', () => {
  const files = [];
  for (let i = 0; i < 3000; i++) files.push({ path: `d/f${i}.md`, size: 1 });
  assert.deepEqual(run(files).wide, []);
  files.push({ path: 'd/sub/x.md', size: 1 });
  assert.deepEqual(run(files).wide, [{ path: 'd', entries: 3001 }]);
  const ok = Array(50).fill('a').join('/') + '/f.md';
  assert.equal(run([{ path: ok, size: 1 }]).deep.length, 0);
  const deep = Array(51).fill('a').join('/') + '/f.md';
  assert.equal(run([{ path: deep, size: 1 }]).deep[0].depth, 51);
});
