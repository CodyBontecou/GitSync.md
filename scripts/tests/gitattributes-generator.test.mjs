import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import test from 'node:test';
import vm from 'node:vm';

const root = new URL('../../', import.meta.url);
const html = await readFile(new URL('site/tools/gitattributes-generator.html', root), 'utf8');
const script = html.match(/<script>\n([\s\S]*?)<\/script>/)[1];
const context = vm.createContext({});
vm.runInContext(`${script};this.Gen = GitattributesGen;`, context);
const gen = context.Gen;
const opts = (name, extra = {}) => ({ ...gen.presets[name], ...extra });

test('built-in self-test passes', () => assert.deepEqual([...gen.selfTest()], []));

test('page makes no network requests', () => {
  assert.ok(!/fetch\(|XMLHttpRequest|sendBeacon|WebSocket/.test(script));
});

test('every preset is commented, deduplicated and has text=auto', () => {
  for (const name of Object.keys(gen.presets)) {
    const { text } = gen.generate(opts(name));
    assert.ok(gen.everyRuleCommented(text), name);
    const rules = text.split('\n').filter(l => l && !l.startsWith('#'));
    assert.equal(new Set(rules).size, rules.length, name);
    assert.ok(rules.includes('* text=auto'));
  }
});

test('LFS lines match git lfs track output', () => {
  const r = gen.generate(opts('obsidian'));
  assert.ok(r.text.includes('\n*.mp4 filter=lfs diff=lfs merge=lfs -text\n'));
  assert.ok(r.text.includes('\n*.png binary\n'));
  assert.ok(r.tracks.includes('git lfs track "*.mp4"'));
  assert.ok(!r.tracks.includes('git lfs track "*.png"'));
});

test('LFS master toggle off writes binary only', () => {
  const r = gen.generate(opts('obsidian', { lfs: false }));
  assert.ok(!r.text.includes('filter=lfs'));
  assert.ok(r.text.includes('\n*.mp4 binary\n'));
});

test('union merge and crlf are off unless requested; custom lines deduplicate', () => {
  const base = gen.generate(opts('static')).text;
  assert.ok(!base.includes('merge=union') && !base.includes('eol=crlf'));
  const r = gen.generate(opts('static', { eolCrlf: true, union: true, linguist: 'documentation', custom: 'Attachments/** filter=lfs diff=lfs merge=lfs -text\nAttachments/** filter=lfs diff=lfs merge=lfs -text' }));
  assert.ok(r.text.includes('*.bat text eol=crlf') && r.text.includes('*.md merge=union') && r.text.includes('*.md linguist-documentation'));
  assert.equal(r.text.split('\n').filter(l => l.startsWith('Attachments/**')).length, 1);
  assert.ok(r.tracks.includes('git lfs track "Attachments/**"'));
  assert.ok(gen.everyRuleCommented(r.text));
});
