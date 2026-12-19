import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import test from 'node:test';
import vm from 'node:vm';

const root = new URL('../../', import.meta.url);
const html = await readFile(new URL('site/tools/wikilink-converter.html', root), 'utf8');
const script = html.match(/<script>\n([\s\S]*?)<\/script>/)[1];
const context = vm.createContext({});
vm.runInContext(`${script};this.WC = WikilinkConverter;`, context);
const WC = context.WC;
const conv = (t, o) => WC.convert(t, o);

test('built-in self-test passes', () => assert.deepEqual([...WC.selfTest()], []));

test('page makes no network requests and loads no external script', () => {
  assert.ok(!/fetch\(|XMLHttpRequest|sendBeacon|WebSocket|importScripts/.test(script));
  assert.ok(!/<script[^>]+src=/.test(html));
});

test('alias, space, ampersand and heading conversions', () => {
  assert.equal(conv('[[My Note|shown]]').output, '[shown](My%20Note.md)');
  assert.equal(conv('[[Q&A]]').output, '[Q&A](Q%26A.md)');
  assert.equal(conv('[[Plan#Day 2: Lisbon (rain?)]]').output, '[Plan > Day 2: Lisbon (rain?)](Plan.md#day-2-lisbon-rain)');
});

test('image size and block reference each warn on their own line', () => {
  const r = conv('text\n![[a.png|300]]\n[[N#^id]]');
  const w = r.log.filter(e => e.type === 'warning').map(e => e.line);
  assert.deepEqual([...w], [2, 3]);
  assert.equal(r.output, 'text\n![a.png](a.png)\n[N](N.md)');
});

test('code, frontmatter and existing links stay unchanged', () => {
  const t = '---\nr: "[[A]]"\n---\n`[[B]]` [x](y)\n```\n[[C]]\n```';
  assert.equal(conv(t).output, t);
  assert.equal(conv(t).converted, 0);
});

test('path map and angle-bracket mode', () => {
  assert.equal(conv('[[Notes]]', { map: 'Notes => dev/C# notes.md' }).output, '[Notes](dev/C%23%20notes.md)');
  assert.equal(conv('[[My Note]]', { enc: 'angle' }).output, '[My Note](<My Note.md>)');
});
