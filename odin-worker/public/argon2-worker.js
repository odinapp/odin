// Runs Argon2id off the main UI thread so unlocking a 5-word code never freezes the page.
// Messages in:  { id, words }
// Messages out: { id, root } | { id, error }
importScripts('/argon2.js');

const SALT = new TextEncoder().encode('odin-share-words');

onmessage = async ({ data }) => {
  const { id, words } = data;
  try {
    const argon2id = globalThis.hashwasm?.argon2id;
    if (!argon2id) throw new Error('This browser could not load the decrypter. Reload the page.');
    const root = await argon2id({
      password: words,
      salt: SALT,
      parallelism: 1,
      iterations: 3,
      memorySize: 64 * 1024,
      hashLength: 32,
      outputType: 'binary',
    });
    postMessage({ id, root: new Uint8Array(root) });
  } catch (e) {
    postMessage({ id, error: String(e?.message ?? e) });
  }
};
