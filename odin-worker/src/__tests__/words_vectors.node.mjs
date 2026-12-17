// Words-code vectors for the browser codec. Runs in Node, not workerd: workerd
// can't compile the Argon2 WebAssembly from bytes. `npm test` runs it.
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { readFileSync } from 'node:fs';

const here = (p) => new URL(p, import.meta.url);
const vectors = JSON.parse(readFileSync(here('../../../packages/odin_core/test/vectors/v3.json')));
// UMD: with no CommonJS or AMD in sight it sets globalThis.hashwasm, as in the browser.
new Function(readFileSync(here('../../public/argon2.js'), 'utf8')).call(globalThis);
const { WORDS } = await import(here('../../public/words.js'));
const v3 = await import(here('../../public/odin-v3.js'));

const w = vectors.words;
const hex = (b) => Buffer.from(b).toString('hex');

assert.equal(WORDS.length, w.count);
assert.equal(createHash('sha256').update(WORDS.join('\n')).digest('hex'), w.listSha256);
assert.equal(hex(await v3.wordsRoot(w.secret)), w.root);
assert.equal(await v3.wordsId(w.secret), w.id);

const salt = Buffer.from(vectors.salt, 'hex');
const keys = await v3.deriveKeys(w.secret, salt);
// Keys are non-extractable; prove them by sealing with the Dart vector key and opening here.
const probe = crypto.getRandomValues(new Uint8Array(12));
const sealed = await crypto.subtle.encrypt(
  { name: 'AES-GCM', iv: probe },
  await crypto.subtle.importKey('raw', Buffer.from(w.manifestKey, 'hex'), 'AES-GCM', false, ['encrypt']),
  new TextEncoder().encode('ok'),
);
assert.equal(new TextDecoder().decode(await crypto.subtle.decrypt({ name: 'AES-GCM', iv: probe }, keys.manifest, sealed)), 'ok');

for (const c of vectors.parse) {
  if ('error' in c) {
    await assert.rejects(v3.resolveShareCode(c.input), Error, c.input);
  } else {
    assert.deepEqual(await v3.resolveShareCode(c.input), { id: c.id, secret: c.secret }, c.input);
  }
}
console.log(`words vectors ok (${vectors.parse.length} parse cases)`);
