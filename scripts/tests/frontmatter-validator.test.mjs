import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import test from 'node:test';
import vm from 'node:vm';

const root = new URL('../../', import.meta.url);
const html = await readFile(new URL('site/tools/frontmatter-validator.html', root), 'utf8');
const script = html.match(/<script>\n([\s\S]*?)<\/script>/)[1];
const context = vm.createContext({});
vm.runInContext(`${script};this.FV = FrontmatterValidator;`, context);
const FV = context.FV;
const at = (r, code) => [...r.issues].filter(i => i.code === code).map(i => i.line);

test('built-in self-test passes', () => assert.deepEqual([...FV.selfTest()], []));

test('page makes no network requests and loads no external script', () => {
  assert.ok(!/fetch\(|XMLHttpRequest|sendBeacon|WebSocket|importScripts/.test(script));
  assert.ok(!/<script[^>]+src=/.test(html));
});

test('example reports each seeded problem on the right line', () => {
  const r = FV.validate(FV.example, 'obsidian');
  assert.deepEqual(at(r, 'deprecated-key'), [2]);
  assert.deepEqual(at(r, 'curly-quotes'), [3]);
  assert.deepEqual(at(r, 'list-string'), [4]);
  assert.deepEqual(at(r, 'unquoted-link'), [5]);
  assert.deepEqual(at(r, 'duplicate'), [8]);
  assert.deepEqual(at(r, 'tab'), [10]);
  assert.equal(r.ok, false);
});

test('fixed example parses cleanly when pasted back in', () => {
  const r = FV.validate(FV.example, 'obsidian');
  assert.ok(r.fixed.includes('aliases:\n  - WR'));
  assert.ok(r.fixed.includes('title: "Weekly review"'));
  assert.ok(r.fixed.includes('related: "[[Project Alpha]]"'));
  assert.ok(r.fixed.includes('created: 2026-12-10T09:30:00'));
  assert.ok(!r.fixed.includes('\t'));
  const again = FV.validate(r.fixed, 'obsidian');
  assert.equal(again.errors, 0);
  assert.equal(again.warnings, 0);
});

test('valid notes report no errors for each target', () => {
  assert.equal(FV.validate('---\ntitle: Hello\ntags:\n  - a\naliases: [x, y]\ndate: 2026-12-10\nrelated: "[[N]]"\ndone: true\n---\nBody', 'obsidian').errors, 0);
  assert.equal(FV.validate('---\ntitle: "Hi: there"\ndate: 2026-12-10T09:30:00Z\ndraft: false\ntags: [a, b]\n---\nBody', 'hugo').errors, 0);
  assert.equal(FV.validate('---\nlayout: post\ndate: 2026-12-10 09:30:00 +0000\npublished: true\n---\nBody', 'jekyll').errors, 0);
  assert.equal(FV.validate('---\na: 1\n---', 'generic').errors, 0);
});

test('TOML passes under Hugo and is flagged elsewhere', () => {
  const t = '+++\ntitle = "x"\n+++\nBody';
  assert.equal(FV.validate(t, 'hugo').errors, 0);
  assert.equal(FV.validate(t, 'obsidian').errors, 1);
  assert.equal(FV.validate(t, 'jekyll').errors, 1);
});

test('JSON frontmatter: accepted by Obsidian and Hugo, not Jekyll', () => {
  const j = '{"title":"x","tags":["a"]}\nBody';
  assert.equal(FV.validate(j, 'obsidian').errors, 0);
  assert.equal(FV.validate(j, 'hugo').errors, 0);
  assert.equal(FV.validate(j, 'jekyll').errors, 1);
  assert.equal(FV.validate(j, 'obsidian').entries.length, 2);
});

test('block placement', () => {
  assert.deepEqual(at(FV.validate('\ufeff---\na: 1\n---', 'obsidian'), 'bom'), [1]);
  assert.deepEqual(at(FV.validate('\n---\na: 1\n---', 'jekyll'), 'blank-before'), [1]);
  assert.deepEqual(at(FV.validate('---\na: 1\n...\nBody', 'obsidian'), 'dots-fence'), [3]);
  assert.deepEqual(at(FV.validate('---\na: 1\nBody', 'obsidian'), 'no-close'), [1]);
  assert.equal(FV.validate('---\na: 1\n...\nBody', 'obsidian').fixed, '---\na: 1\n---');
});

test('YAML syntax errors', () => {
  const r = FV.validate('---\na:b\nt: Git: a guide\nu: @home\nv: `x`\nw: %5\nx: "open\n---', 'generic');
  assert.deepEqual(at(r, 'no-space'), [2]);
  assert.deepEqual(at(r, 'colon-space'), [3]);
  assert.deepEqual(at(r, 'special-start'), [4, 5, 6]);
  assert.deepEqual(at(r, 'quote'), [7]);
  assert.ok(r.fixed.includes('a: b') && r.fixed.includes('t: "Git: a guide"') && r.fixed.includes('u: "@home"'));
  assert.deepEqual(at(FV.validate('---\ntags:\n  - a\n   - b\n---', 'generic'), 'list-indent'), [4]);
});

test('advanced YAML warns instead of erroring', () => {
  const r = FV.validate('---\nz: |\n  text\nk: >\n  folded\nanchor: &x one\nref: *x\ndeep:\n  a:\n    b: 1\n---', 'generic');
  assert.equal(r.errors, 0);
  assert.ok(r.issues.some(i => i.code === 'advanced' && /advanced YAML, not checked/.test(i.msg)));
});

test('Obsidian rules', () => {
  const n = FV.validate('---\nmeta:\n  a: 1\n---', 'obsidian');
  assert.equal(n.errors, 0);
  assert.deepEqual(at(n, 'nested'), [2]);
  const t = FV.validate('---\ntags:\n  - #proj\n  - two words\n---', 'obsidian');
  assert.deepEqual(at(t, 'tag-hash'), [3]);
  assert.deepEqual(at(t, 'tag-space'), [4]);
  assert.ok(t.fixed.includes('  - proj') && t.fixed.includes('  - two-words'));
  const d = FV.validate('---\ndue: 12/10/2026\ndate: 2026-12-10\n---', 'obsidian');
  assert.deepEqual(at(d, 'date-format'), [2]);
  assert.ok(FV.validate('---\na: 1\n---', 'obsidian').issues.some(i => i.code === 'vault-types'));
  const dup = FV.validate('---\ntag: a\ntags:\n  - b\n---', 'obsidian');
  assert.ok(dup.fixed.includes('tag: a'), 'no rename when the plural key exists');
});

test('Hugo and Jekyll rules', () => {
  const h = FV.validate('---\ndate: soon\ndraft: "true"\ntags: a, b\n---', 'hugo');
  assert.deepEqual(at(h, 'hugo-date'), [2]);
  assert.deepEqual(at(h, 'hugo-draft'), [3]);
  assert.deepEqual(at(h, 'hugo-tags'), [4]);
  assert.equal(FV.validate(h.fixed, 'hugo').errors, 0);
  const j = FV.validate('---\ndate: 12/10/2026\npublished: yes\n---', 'jekyll');
  assert.deepEqual(at(j, 'jekyll-date'), [2]);
  assert.deepEqual(at(j, 'jekyll-published'), [3]);
});

test('duplicates are flagged for every target', () => {
  for (const t of ['obsidian', 'hugo', 'jekyll', 'generic']) assert.deepEqual(at(FV.validate('---\na: 1\na: 2\n---', t), 'duplicate'), [3]);
});

test('curly quotes in lists and flow lists', () => {
  const r = FV.validate('---\ntags: [“a”, “b”]\nt: ‘x’\nl:\n  - “q”\n---', 'generic');
  assert.equal(at(r, 'curly-quotes').length, 4);
  assert.equal(FV.validate(r.fixed, 'generic').errors, 0);
});

test('empty input and no frontmatter', () => {
  assert.equal(FV.validate('', 'obsidian').empty, true);
  assert.deepEqual(at(FV.validate('Just text', 'obsidian'), 'no-frontmatter'), [1]);
});

test('CRLF input, comments and untouched lines survive the fixes', () => {
  const r = FV.validate('---\r\ntitle: A # keep\r\n# note\r\ntags: a, b\r\n---\r\nbody', 'obsidian');
  assert.deepEqual(at(r, 'list-string'), [4]);
  assert.equal(r.fixed, '---\ntitle: A # keep\n# note\ntags:\n  - a\n  - b\n---');
});

test('"tags: #a, #b" keeps the tags in the fixed text', () => {
  const r = FV.validate('---\ntags: #a, #b\n---', 'obsidian');
  assert.deepEqual(at(r, 'tag-hash'), [2]);
  assert.equal(r.fixed, '---\ntags:\n  - a\n  - b\n---');
  assert.equal(FV.validate(r.fixed, 'obsidian').errors, 0);
});

test('valid YAML that looks unusual is not an error', () => {
  const r = FV.validate('---\nurl: https://x.com/a:b\ntime: 10:30\nempty:\ndesc: "line one\n  line two"\nit: It’s fine\n"my key": 1\n---', 'obsidian');
  assert.equal(r.errors, 0);
  assert.equal(FV.validate('---\n---\nbody', 'generic').errors, 0);
});

test('duplicate fix comments out the later key and its list, keeping the data', () => {
  const r = FV.validate('---\na:\n  - 1\na:\n  - 2\nb: 1\n---', 'generic');
  assert.deepEqual(at(r, 'duplicate'), [4]);
  assert.equal(r.fixed, '---\na:\n  - 1\n# a:\n#   - 2\nb: 1\n---');
  assert.equal(FV.validate(r.fixed, 'generic').errors, 0);
});

test('stray list item, text after a quote and Jekyll ISO date', () => {
  assert.deepEqual(at(FV.validate('---\ntitle: x\n- foo\n---', 'generic'), 'stray-item'), [3]);
  assert.deepEqual(at(FV.validate('---\ntitle: "a" b\n---', 'generic'), 'after-quote'), [2]);
  const j = FV.validate('---\ndate: 2026-12-10T09:30:00\n---', 'jekyll');
  assert.deepEqual(at(j, 'jekyll-date'), [2]);
  assert.equal(j.fixed, '---\ndate: 2026-12-10 09:30:00\n---');
  assert.equal(FV.validate('---\ndate: 2026-12-10 09:30:00 -0500\n---', 'jekyll').issues.filter(i => i.code === 'jekyll-date').length, 0);
});

test('every fixed output for the sample inputs re-validates without errors', () => {
  for (const t of ['obsidian', 'hugo', 'jekyll', 'generic']) {
    const r = FV.validate('---\ntitle: “Hi”\nu: @home\nt: Git: a guide\na:b\nx:\n\t- 1\n---', t);
    assert.equal(FV.validate(r.fixed, t).errors, 0, t);
  }
});
