import assert from 'node:assert/strict';
import { createHash, createPublicKey, webcrypto } from 'node:crypto';
import { readFile } from 'node:fs/promises';
import test from 'node:test';
import vm from 'node:vm';

const root = new URL('../../', import.meta.url);
const html = await readFile(new URL('site/tools/ssh-key-generator.html', root), 'utf8');
const script = html.match(/<script>\n([\s\S]*?)<\/script>/)[1];
const context = vm.createContext({ TextEncoder, Uint8Array, Uint32Array, Promise, Error, btoa });
vm.runInContext(`${script};this.S = SshKeyGen;`, context);
const S = context.S;

const read32 = (b, o) => ((b[o] << 24) | (b[o + 1] << 16) | (b[o + 2] << 8) | b[o + 3]) >>> 0;
function strings(b, o) {
  const len = read32(b, o);
  return [b.subarray(o + 4, o + 4 + len), o + 4 + len];
}

async function make(comment) {
  const k = await S.generate(webcrypto, comment);
  const lines = k.privateKey.trimEnd().split('\n');
  return { k, lines };
}

test('page has no network, storage or external script use', () => {
  assert.doesNotMatch(script, /fetch\s*\(|XMLHttpRequest|localStorage|sessionStorage|indexedDB|document\.cookie|sendBeacon|WebSocket/);
  assert.doesNotMatch(html, /<script[^>]+src=/);
});

for (const comment of ['gitsync-iphone', 'my phone key 2026', '']) {
  test(`generated key is a well-formed openssh-key-v1 (comment "${comment}")`, async () => {
    const { k, lines } = await make(comment);
    assert.equal(lines[0], '-----BEGIN OPENSSH PRIVATE KEY-----');
    assert.equal(lines.at(-1), '-----END OPENSSH PRIVATE KEY-----');
    assert.ok(lines.slice(1, -2).every((l) => l.length === 70));
    assert.ok(lines.at(-2).length <= 70);
    const b = Buffer.from(lines.slice(1, -1).join(''), 'base64');
    assert.equal(b.subarray(0, 15).toString('latin1'), 'openssh-key-v1\0');
    let o = 15, s;
    for (const expected of ['none', 'none', '']) { [s, o] = strings(b, o); assert.equal(Buffer.from(s).toString(), expected); }
    assert.equal(read32(b, o), 1); o += 4;
    let blob; [blob, o] = strings(b, o);
    let section; [section, o] = strings(b, o);
    assert.equal(o, b.length);
    assert.equal(section.length % 8, 0);
    assert.equal(read32(section, 0), read32(section, 4));
    let p = 8, type, pub, priv, cm;
    [type, p] = strings(section, p); [pub, p] = strings(section, p); [priv, p] = strings(section, p); [cm, p] = strings(section, p);
    assert.equal(Buffer.from(type).toString(), 'ssh-ed25519');
    assert.equal(pub.length, 32);
    assert.equal(priv.length, 64);
    assert.deepEqual([...priv.subarray(32)], [...pub]);
    assert.equal(Buffer.from(cm).toString(), comment);
    section.subarray(p).forEach((v, i) => assert.equal(v, i + 1));
    // public line and fingerprint agree with the blob
    const [kind, data, ...rest] = k.publicLine.split(' ');
    assert.equal(kind, 'ssh-ed25519');
    assert.deepEqual(Buffer.from(data, 'base64'), Buffer.from(blob));
    assert.equal(rest.join(' '), comment);
    assert.equal(k.fingerprint, 'SHA256:' + createHash('sha256').update(blob).digest('base64').replace(/=+$/, ''));
    // the seed derives the same public key (Node's own Ed25519)
    const der = Buffer.concat([Buffer.from('302e020100300506032b657004220420', 'hex'), Buffer.from(priv.subarray(0, 32))]);
    const derived = createPublicKey({ key: der, format: 'der', type: 'pkcs8' }).export({ format: 'der', type: 'spki' }).subarray(-32);
    assert.deepEqual([...derived], [...pub]);
  });
}

test('format is deterministic for fixed inputs and pads with 1,2,3', () => {
  const seed = new Uint8Array(32).fill(1), pub = new Uint8Array(32).fill(2);
  const a = S.format(seed, pub, 'x', 7), b = S.format(seed, pub, 'x', 7);
  assert.equal(a.privateKey, b.privateKey);
  assert.equal(a.publicLine.split(' ').length, 3);
});

test('comment validation', () => {
  assert.equal(S.checkComment('  a b  ').comment, 'a b');
  assert.ok(S.checkComment('a\nb').error);
  assert.ok(S.checkComment('x'.repeat(201)).error);
});

test('unsupported browsers resolve false instead of throwing', async () => {
  assert.equal(await S.supported(undefined), false);
  assert.equal(await S.supported({}), false);
  assert.equal(await S.supported({ getRandomValues() {}, subtle: { generateKey() { return Promise.reject(new Error('nope')); } } }), false);
  assert.equal(await S.supported({ getRandomValues() {}, subtle: { generateKey() { throw new Error('nope'); } } }), false);
  assert.equal(await S.supported(webcrypto), true);
});
