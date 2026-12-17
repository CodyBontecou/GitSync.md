import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import test from 'node:test';
import vm from 'node:vm';

const root = new URL('../../', import.meta.url);
const html = await readFile(new URL('site/tools/filename-checker.html', root), 'utf8');
const script = html.match(/<script>\n([\s\S]*?)<\/script>/)[1];
const context = vm.createContext({});
vm.runInContext(`${script};this.FC = FilenameChecker;`, context);
const FC = context.FC;
const rules = (text) => [...new Set(FC.analyze(text).rows.map(r => r.rule))].sort();

test('built-in self-test passes', () => assert.deepEqual([...FC.selfTest()], []));

test('page makes no network requests and loads no external script', () => {
  assert.ok(!/fetch\(|XMLHttpRequest|sendBeacon|WebSocket|importScripts|FileReader/.test(script));
  assert.ok(!/<script[^>]+src=/.test(html));
});

test('example list triggers every rule and keeps clean names out', () => {
  const r = FC.analyze(FC.example);
  const fired = new Set(r.rows.map(x => x.rule));
  for (const rule of ['reserved-chars', 'reserved-name', 'trailing', 'case-collision', 'unicode-collision', 'length', 'segment-length', 'obsidian-chars', 'hidden', 'leading-space', 'emoji']) {
    assert.ok(fired.has(rule), rule);
  }
  const paths = new Set(r.rows.map(x => x.path));
  for (const clean of ['README.md', 'Recipes/pasta.md', '.obsidian/app.json']) assert.ok(!paths.has(clean), clean);
});

test('collisions are found across folders and suggestions do not collide', () => {
  const r = FC.analyze('Daily/Note.md\ndaily/note.md\nDaily/note-1.md');
  assert.equal(r.caseCollisions, 2);
  assert.equal(r.renames.length, 1);
  assert.equal(r.renames[0].to, 'daily/note-2.md');
});

test('NFC and NFD forms are flagged', () => {
  assert.deepEqual(rules('Caf\u00e9/a.md\nCafe\u0301/a.md'), ['unicode-collision']);
});

test('backslashes are separators and .git is skipped', () => {
  assert.deepEqual([...FC.parse('a\\b.md\n.git/config\n\n./c.md')], ['a/b.md', 'c.md']);
});

test('git mv script quotes paths and uses two steps for case-only renames', () => {
  assert.equal(FC.gitMv('My Notes/a b.md', 'My Notes/a-b.md'), "git mv 'My Notes/a b.md' 'My Notes/a-b.md'");
  assert.equal(FC.gitMv("it's.md", 'x.md'), "git mv 'it'\\''s.md' 'x.md'");
  assert.equal(FC.gitMv('Note.md', 'note.md'), "git mv 'Note.md' 'Note.md.tmp-rename' && git mv 'Note.md.tmp-rename' 'note.md'");
});

test('suggested renames', () => {
  const t = (p) => FC.analyze(p).renames[0].to;
  assert.equal(t('a/Plan <x>?.md'), 'a/Plan -x--.md');
  assert.equal(t('docs/AUX.md'), 'docs/AUX-1.md');
  assert.equal(t('CON'), 'CON-1');
  assert.equal(t('x/Today. '), 'x/Today');
  assert.equal(t('Ch #1 [a]^b|c.md'), 'Ch -1 -a--b-c.md');
});

test('summary line and CSV', () => {
  const r = FC.analyze('a:b.md\nDaily/Note.md\ndaily/note.md\nx#y.md');
  assert.equal(r.summary, '4 paths checked · 1 break on Windows · 2 case collisions · 1 Obsidian link problems');
  const csv = FC.csv(r);
  assert.ok(csv.startsWith('path,severity,rule,problem,platforms,suggested rename\r\n'));
});
