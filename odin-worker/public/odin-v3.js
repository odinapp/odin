// Odin v3/v4 codec. Plain ES module, WebCrypto only, no build step.
// Mirrors packages/odin_core/lib/src/odin_v3.dart and share_code.dart.
// Legacy 5-word codes derive Argon2id inside /argon2-worker.js (which loads
// /argon2.js under its own worker CSP).

import { WORDS } from './words.js';

export const CHUNK_PT = 1 << 20;
export const TAG_LEN = 16;
export const CHUNK_CT = CHUNK_PT + TAG_LEN;
export const PART_CHUNKS = 8;
export const PART_SIZE = CHUNK_CT * PART_CHUNKS;
export const V4_PART_CHUNKS = 32;
export const V4_PART_SIZE = CHUNK_CT * V4_PART_CHUNKS;
export const MANIFEST_CT_MAX = 65536;
export const PARALLEL_STREAMS = 4;
export const PARALLEL_MIN_BYTES = 2 * PART_SIZE;
const DECRYPT_CONCURRENCY = 6;

const chunkCount = (plainLen) => Math.max(1, Math.ceil(plainLen / CHUNK_PT));

export const partCountFor = (ctSize) => Math.max(1, Math.ceil(ctSize / PART_SIZE));

export function ctLen(plainLen) {
  if (!Number.isSafeInteger(plainLen) || plainLen < 0) throw new RangeError('plainLen');
  const ct = plainLen + TAG_LEN * chunkCount(plainLen);
  if (!Number.isSafeInteger(ct)) throw new RangeError('plainLen');
  return ct;
}

/**
 * Splits a payload into `streams` contiguous chunk-aligned byte ranges for parallel Range fetches.
 * Each entry covers chunks `[startChunk, endChunk)` at ciphertext bytes `[byteStart, byteEnd]`
 * and plaintext offset `plainOffset`.
 */
export function planRanges(ctSize, plainSize, streams = PARALLEL_STREAMS) {
  if (!Number.isSafeInteger(plainSize) || plainSize < 0 || !Number.isSafeInteger(ctSize) || ctSize !== ctLen(plainSize)) {
    throw new Error('Ciphertext size does not match the manifest.');
  }
  const chunks = chunkCount(plainSize);
  const count = Math.max(1, Math.min(streams, chunks));
  const out = [];
  for (let r = 0; r < count; r++) {
    const startChunk = Math.floor((r * chunks) / count);
    const endChunk = Math.floor(((r + 1) * chunks) / count);
    const byteStart = startChunk * CHUNK_CT;
    const byteEnd = endChunk === chunks ? ctSize - 1 : endChunk * CHUNK_CT - 1;
    out.push({ startChunk, endChunk, byteStart, byteEnd, plainOffset: startChunk * CHUNK_PT });
  }
  return out;
}

// ---- Share code ----------------------------------------------------------

/** `text` and `vars` let the receive page say it in another language. An array in `vars` is a choice. */
function codeError(text, vars = {}) {
  const message = text.replace(/\{(\w+)\}/g, (_, k) => (Array.isArray(vars[k]) ? vars[k].join(' or ') : vars[k]));
  return Object.assign(new Error(message), { text, vars });
}

function normalize(s) {
  // Strip before uppercasing: 'ß' and 'ı' uppercase into ASCII letters, and
  // Dart and JavaScript disagree on which ones do.
  const out = s
    .replace(/[^0-9A-Za-z]/g, '')
    .toUpperCase()
    .replace(/O/g, '0')
    .replace(/[IL]/g, '1');
  if (out.includes('U')) throw codeError('Codes never contain the letter U.');
  return out;
}

function fromSymbols(id, secret) {
  if (id.length !== 8 || secret.length !== 20) throw codeError('That link is not valid.');
  return { id, secret };
}

export const WORD_COUNT = 5;
const WORD_SET = new Set(WORDS);

function oneEditApart(a, b) {
  if (Math.abs(a.length - b.length) > 1) return false;
  let i = 0;
  while (i < a.length && i < b.length && a[i] === b[i]) i++;
  if (a.length === b.length) {
    return (
      a.slice(i + 1) === b.slice(i + 1) ||
      (i + 1 < a.length && a[i] === b[i + 1] && a[i + 1] === b[i] && a.slice(i + 2) === b.slice(i + 2))
    );
  }
  return a.length > b.length ? a.slice(i + 1) === b.slice(i) : a.slice(i) === b.slice(i + 1);
}

function word(token) {
  if (WORD_SET.has(token)) return token;
  const near = WORDS.filter((w) => oneEditApart(w, token));
  if (near.length === 1) return near[0];
  if (near.length === 0) throw codeError('"{word}" is not one of the code words.', { word: token });
  throw codeError('"{word}": did you mean {options}?', { word: token, options: near.slice(0, 3) });
}

// Split before lowercasing: 'İ' lowercases to a plain 'i' in Dart but not here, so only ASCII letters count.
const wordTokens = (input) =>
  input
    .split(/[^A-Za-z]+/)
    .filter(Boolean)
    .map((t) => t.toLowerCase());

/** True when `input` has digits other than the numbers of a list ("1 tiger 2 taco"). */
const hasCodeDigits = (input) => /[0-9]/.test(input.replace(/\b[0-9]{1,2}\b/g, ''));

/**
 * The five code words in a row inside `input`. Null when there are none, or when more than one five
 * fits: some code words ("send", "open") are also everyday words, and a wrong guess would look like
 * an ended link.
 */
export function codeWordsIn(input) {
  const tokens = wordTokens(input);
  const found = new Set();
  for (let i = 0; i + WORD_COUNT <= tokens.length; i++) {
    const five = tokens.slice(i, i + WORD_COUNT);
    if (five.every((w) => WORD_SET.has(w))) found.add(five.join('-'));
  }
  return found.size === 1 ? [...found][0].split('-') : null;
}

/** Typed or pasted words to the canonical "a-b-c-d-e". */
function canonicalWords(input) {
  const five = codeWordsIn(input);
  if (five) return five.join('-');
  const tokens = wordTokens(input);
  if (tokens.length === 0) throw codeError('Type the 5 words, or paste the link.');
  if (tokens.length !== WORD_COUNT) throw codeError('A code is {count} words. This has {found}.', { count: WORD_COUNT, found: tokens.length });
  return tokens.map(word).join('-');
}

const SPLIT_LINK_SECRET = /^[A-Za-z0-9_-]{21}[AQgw]$/;

export const isWordsSecret = (secret) => {
  const parts = secret.split('-');
  return parts.length === WORD_COUNT && parts.every((w) => /^[a-z]+$/.test(w));
};

export const isV4SplitSecret = (secret) =>
  typeof secret === 'string' && SPLIT_LINK_SECRET.test(secret) && !isWordsSecret(secret);

/** Generates a 128-bit random URL-safe base64 link secret (22 chars, 0 ms KDF). */
export function newSplitLinkSecret() {
  const bytes = new Uint8Array(16);
  for (;;) {
    crypto.getRandomValues(bytes);
    let bin = '';
    for (const b of bytes) bin += String.fromCharCode(b);
    const s = btoa(bin).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
    if (isV4SplitSecret(s)) return s;
  }
}

function decodeSplitSecret(secret) {
  const padded = secret.replace(/-/g, '+').replace(/_/g, '/') + '==';
  const bin = atob(padded);
  return Uint8Array.from(bin, (c) => c.charCodeAt(0));
}

/**
 * Accepts a share link or a typed code, without the slow key step. Returns
 * {id, secret}; a words code has id null until resolveShareCode.
 */
export function parseShareCode(input) {
  const m = /\/d\//i.exec(input);
  if (m) {
    const rest = input.slice(m.index + 3).trim();
    const hash = rest.indexOf('#');
    if (hash < 0) throw codeError('That link is missing its secret.');
    const id = rest.slice(0, hash).split(/[/?]/)[0];
    // A link pasted from a chat often has more text after it.
    const word = rest.slice(hash + 1).split(/\s/)[0];
    if (id === '') return { id: null, secret: canonicalWords(word) };
    // ...and often ends a sentence: "…#7XK2QF9MPR4TW8ZDH3NV." No secret ends in one of these.
    const fragment = word.replace(/[.,;:!?)\]}>'"]+$/, '');
    const normId = normalize(id);
    if (normId.length === 8 && isV4SplitSecret(fragment)) {
      return { id: normId, secret: fragment };
    }
    // Reject malformed base64url split fragments (e.g. bad trailing bits, `=`, `_`,
    // or hyphen-bearing 22-char strings) instead of normalizing them into a v3 secret.
    if (!/^(?:[0-9A-Za-z]{20}|[0-9A-Za-z]{4}(?:-[0-9A-Za-z]{4}){4})$/.test(fragment)) {
      throw codeError('That link is not valid.');
    }
    return fromSymbols(normId, normalize(fragment));
  }
  // v3 codes almost always have a digit; words only have the numbers of a list.
  if (codeWordsIn(input) || !hasCodeDigits(input)) {
    try {
      return { id: null, secret: canonicalWords(input) };
    } catch (e) {
      // The rare all-letter v3 code: 28 symbols and no U. Five words with a slip each can also be 28
      // letters, so words get the first try.
      const all = input.replace(/[^0-9A-Za-z]/g, '');
      if (all.length !== 28 || /u/i.test(all)) throw e;
    }
  }
  const symbols = normalize(input);
  if (symbols.length !== 28) throw codeError('That code is not complete.');
  return fromSymbols(symbols.slice(0, 8), symbols.slice(8));
}

/** parseShareCode, then the words id (Argon2id, about a second). */
export async function resolveShareCode(input) {
  const c = parseShareCode(input);
  return c.id === null ? { id: await wordsId(c.secret), secret: c.secret } : c;
}

/** 5 random words. Rejection sampling, so every word is equally likely. Same as newWords in share_code.dart. */
export function newWords() {
  const fair = 2 ** 32 - (2 ** 32 % WORDS.length);
  const out = [];
  while (out.length < WORD_COUNT) {
    const [n] = crypto.getRandomValues(new Uint32Array(1));
    if (n < fair) out.push(WORDS[n % WORDS.length]);
  }
  return out.join('-');
}

const CROCKFORD = '0123456789ABCDEFGHJKMNPQRSTVWXYZ';
const ARGON2_SALT = new TextEncoder().encode('odin-share-words');
const ARGON2_WORKER_IDLE_MS = 10_000;
const roots = new Map();
let argon2Worker = null;
let argon2WorkerCtor = null;
let argon2Seq = 0;
let argon2IdleTimer = null;
const argon2Pending = new Map();

function scheduleArgon2Shutdown() {
  if (argon2IdleTimer !== null) clearTimeout(argon2IdleTimer);
  if (argon2Pending.size > 0 || !argon2Worker) return;
  argon2IdleTimer = setTimeout(() => {
    argon2IdleTimer = null;
    if (argon2Pending.size === 0 && argon2Worker) {
      argon2Worker.terminate();
      argon2Worker = null;
    }
  }, ARGON2_WORKER_IDLE_MS);
}

function computeWordsRoot(words) {
  if (typeof Worker !== 'function') {
    const argon2id = globalThis.hashwasm?.argon2id;
    if (!argon2id) {
      return Promise.reject(new Error('This browser could not load the decrypter. Reload the page.'));
    }
    return argon2id({
      password: words,
      salt: ARGON2_SALT,
      parallelism: 1,
      iterations: 3,
      memorySize: 64 * 1024,
      hashLength: 32,
      outputType: 'binary',
    });
  }
  if (argon2WorkerCtor !== Worker) {
    argon2WorkerCtor = Worker;
    if (argon2IdleTimer !== null) {
      clearTimeout(argon2IdleTimer);
      argon2IdleTimer = null;
    }
    if (argon2Worker) {
      argon2Worker.terminate();
      argon2Worker = null;
    }
  }
  if (!argon2Worker) {
    try {
      const w = new Worker('/argon2-worker.js');
      w.onmessage = ({ data }) => {
        const entry = argon2Pending.get(data.id);
        if (!entry) return;
        argon2Pending.delete(data.id);
        scheduleArgon2Shutdown();
        if (data.error !== undefined) entry.reject(new Error(data.error));
        else entry.resolve(data.root instanceof Uint8Array ? data.root : new Uint8Array(data.root));
      };
      w.onerror = (e) => {
        e?.preventDefault?.();
        if (argon2Worker === w) argon2Worker = null;
        w.terminate();
        const inflight = [...argon2Pending.values()];
        argon2Pending.clear();
        for (const entry of inflight) {
          entry.reject(new Error('This browser could not load the decrypter. Try again.'));
        }
      };
      argon2Worker = w;
    } catch {
      return Promise.reject(new Error('This browser could not load the decrypter. Try again.'));
    }
  }
  if (argon2IdleTimer !== null) {
    clearTimeout(argon2IdleTimer);
    argon2IdleTimer = null;
  }
  return new Promise((resolve, reject) => {
    const id = ++argon2Seq;
    argon2Pending.set(id, { words, resolve, reject });
    argon2Worker.postMessage({ id, words });
  });
}

/** The 32-byte root of a words code. Must match wordsRoot in share_code.dart. */
export function wordsRoot(words) {
  let root = roots.get(words);
  if (!root) {
    root = computeWordsRoot(words);
    root.catch(() => roots.delete(words));
    roots.set(words, root);
    // Every code tried on this page lands here; keep the few a retry or a download can still need.
    if (roots.size > 16) roots.delete(roots.keys().next().value);
  }
  return root;
}

/** The server id of a words code: 80 bits of HKDF(root), 16 symbols. */
export async function wordsId(words) {
  const ikm = await crypto.subtle.importKey('raw', await wordsRoot(words), 'HKDF', false, ['deriveBits']);
  const bits = new Uint8Array(
    await crypto.subtle.deriveBits(
      { name: 'HKDF', hash: 'SHA-256', salt: new Uint8Array(0), info: new TextEncoder().encode('odin/words/id') },
      ikm,
      80,
    ),
  );
  let out = '';
  let acc = 0;
  let n = 0;
  for (const b of bits) {
    acc = (acc << 8) | b;
    n += 8;
    while (n >= 5) {
      n -= 5;
      out += CROCKFORD[(acc >> n) & 31];
    }
    acc &= (1 << n) - 1;
  }
  return out;
}

// ---- Keys ----------------------------------------------------------------

/** HKDF-SHA256 -> non-extractable AES-256-GCM keys {manifest, payload}. */
export async function deriveKeys(secret, salt) {
  if (salt.length !== 16) throw new RangeError('salt must be 16 bytes');
  const split = isV4SplitSecret(secret);
  const raw = split
    ? decodeSplitSecret(secret)
    : isWordsSecret(secret)
      ? await wordsRoot(secret)
      : new TextEncoder().encode(secret);
  const ikm = await crypto.subtle.importKey('raw', raw, 'HKDF', false, ['deriveKey']);
  const prefix = split ? 'odin/v4' : 'odin/v3';
  const derive = (info) =>
    crypto.subtle.deriveKey(
      { name: 'HKDF', hash: 'SHA-256', salt, info: new TextEncoder().encode(info) },
      ikm,
      { name: 'AES-GCM', length: 256 },
      false,
      ['encrypt', 'decrypt'],
    );
  return { manifest: await derive(`${prefix}/manifest`), payload: await derive(`${prefix}/payload`) };
}

/** Derives AES-256-GCM keys from a 32-byte P-256 OPRF output (0 MiB RAM, ~2 ms). */
export async function deriveOprfKeys(oprfOutput, salt) {
  if (salt.length !== 16) throw new RangeError('salt must be 16 bytes');
  if (oprfOutput.byteLength !== 32) throw new RangeError('oprfOutput must be 32 bytes');
  const ikm = await crypto.subtle.importKey('raw', oprfOutput, 'HKDF', false, ['deriveKey']);
  const derive = (info) =>
    crypto.subtle.deriveKey(
      { name: 'HKDF', hash: 'SHA-256', salt, info: new TextEncoder().encode(info) },
      ikm,
      { name: 'AES-GCM', length: 256 },
      false,
      ['encrypt', 'decrypt'],
    );
  return { manifest: await derive('odin/v4/oprf/manifest'), payload: await derive('odin/v4/oprf/payload') };
}

// ---- Chunks --------------------------------------------------------------

// STREAM nonce: 11-byte big-endian counter, then 1 only on the final chunk.
function nonce(counter, last) {
  const n = new Uint8Array(12);
  for (let k = 10, c = counter; k >= 0 && c > 0; k--, c = Math.floor(c / 256)) n[k] = c % 256;
  n[11] = last ? 1 : 0;
  return n;
}

async function seal(key, plain, i, last) {
  return new Uint8Array(await crypto.subtle.encrypt({ name: 'AES-GCM', iv: nonce(i, last) }, key, plain));
}

/**
 * The sealed bytes of 1-based `part` of `source`, a Blob. Seal a part once and resend those bytes on a retry:
 * reading the file again could seal different bytes under the same key and nonce.
 */
export async function sealPart(keys, source, part) {
  const plainLen = source.size;
  const chunks = chunkCount(plainLen);
  if (!Number.isSafeInteger(part) || part < 1 || part > partCountFor(ctLen(plainLen))) throw new RangeError('part');
  const start = (part - 1) * PART_CHUNKS;
  const end = Math.min(part * PART_CHUNKS, chunks);
  const from = start * CHUNK_PT;
  const plain = new Uint8Array(await source.slice(from, Math.min(end * CHUNK_PT, plainLen)).arrayBuffer());
  if (plain.length !== Math.min(end * CHUNK_PT, plainLen) - from) throw new Error('The file changed.');
  const sealed = await Promise.all(
    Array.from({ length: end - start }, (_, k) =>
      seal(keys.payload, plain.subarray(k * CHUNK_PT, (k + 1) * CHUNK_PT), start + k, start + k === chunks - 1),
    ),
  );
  const out = new Uint8Array(plain.length + TAG_LEN * sealed.length);
  sealed.forEach((ct, k) => out.set(ct, k * CHUNK_CT));
  return out;
}

/** Seals the manifest as one final chunk. Past MANIFEST_CT_MAX, files are dropped from the end; fileCount stays. */
export async function sealManifest(keys, manifest) {
  const size = (v) => new TextEncoder().encode(JSON.stringify(v)).length;
  let kept = manifest;
  if (size(manifest) + TAG_LEN > MANIFEST_CT_MAX && Array.isArray(manifest.files)) {
    let budget = MANIFEST_CT_MAX - TAG_LEN - size({ ...manifest, files: [] });
    let keep = 0;
    for (const f of manifest.files) {
      budget -= size(f) + (keep > 0 ? 1 : 0);
      if (budget < 0) break;
      keep++;
    }
    kept = { ...manifest, files: manifest.files.slice(0, keep) };
  }
  const plain = new TextEncoder().encode(JSON.stringify(kept));
  if (plain.length + TAG_LEN > MANIFEST_CT_MAX) throw new Error('The file name is too long.');
  return seal(keys.manifest, plain, 0, true);
}

async function open(key, ct, i, last) {
  try {
    return new Uint8Array(await crypto.subtle.decrypt({ name: 'AES-GCM', iv: nonce(i, last) }, key, ct));
  } catch {
    throw new Error(`Chunk ${i} failed authentication.`);
  }
}

/** Opens the sealed manifest (one final chunk under the manifest key). */
export async function openManifest(keys, sealed) {
  if (sealed.length < TAG_LEN || sealed.length > MANIFEST_CT_MAX) throw new Error('The manifest has an invalid size.');
  let plain;
  try {
    plain = await open(keys.manifest, sealed, 0, true);
  } catch {
    throw new Error("That code doesn't match this file.");
  }
  let manifest;
  try {
    manifest = JSON.parse(new TextDecoder('utf-8', { fatal: true }).decode(plain));
  } catch {
    throw new Error('The manifest is not valid JSON.');
  }
  if (typeof manifest !== 'object' || manifest === null || Array.isArray(manifest)) {
    throw new Error('The manifest is not valid JSON.');
  }
  return manifest;
}

/**
 * TransformStream from ciphertext bytes (any piece sizes) to plaintext chunks.
 * Starts at chunk `startChunk` and stops at `endChunk` (default: total chunks) for ranged
 * resume or parallel range downloads. Uses a pipelined FIFO queue of up to `concurrency`
 * in-flight WebCrypto decrypts while emitting strictly in chunk order only after each chunk's
 * tag verifies; any failure errors the stream, and the caller must discard what it already wrote.
 * @param {{ payload: CryptoKey }} keys
 * @param {{ ctSize: number, plainSize: number, startChunk?: number, endChunk?: number, concurrency?: number }} opts
 */
export function decryptStream(
  keys,
  { ctSize, plainSize, startChunk = 0, endChunk, concurrency = DECRYPT_CONCURRENCY },
) {
  if (!Number.isSafeInteger(plainSize) || plainSize < 0 || !Number.isSafeInteger(ctSize)) {
    throw new Error('Ciphertext size does not match the manifest.');
  }
  let expectedCt;
  try {
    expectedCt = ctLen(plainSize);
  } catch {
    throw new Error('Ciphertext size does not match the manifest.');
  }
  if (ctSize !== expectedCt) {
    throw new Error('Ciphertext size does not match the manifest.');
  }
  const chunks = chunkCount(plainSize);
  if (!Number.isSafeInteger(startChunk) || startChunk < 0 || startChunk >= chunks) throw new RangeError('startChunk');
  const limit = endChunk === undefined ? chunks : endChunk;
  if (!Number.isSafeInteger(limit) || limit <= startChunk || limit > chunks) throw new RangeError('endChunk');
  const maxInFlight = Math.max(1, concurrency | 0);
  const lastLen = ctSize - (chunks - 1) * CHUNK_CT;
  const chunkLen = (idx) => (idx === chunks - 1 ? lastLen : CHUNK_CT);
  let buf = null;
  let fill = 0;
  let i = startChunk;
  const pending = [];

  const enqueueDecrypt = (ct, idx) => {
    const p = open(keys.payload, ct, idx, idx === chunks - 1);
    p.catch(() => {});
    pending.push(p);
  };

  return new TransformStream({
    async transform(piece, controller) {
      for (let at = 0; at < piece.length; ) {
        if (i === limit) throw new Error('Trailing bytes after the final chunk.');
        const total = chunkLen(i);
        if (fill === 0 && piece.length - at >= total) {
          const ct = piece.slice(at, at + total);
          at += total;
          enqueueDecrypt(ct, i);
          i++;
        } else {
          if (buf === null) buf = new Uint8Array(total);
          const want = total - fill;
          const take = Math.min(want, piece.length - at);
          buf.set(piece.subarray(at, at + take), fill);
          fill += take;
          at += take;
          if (take === want) {
            const ct = buf;
            buf = null;
            fill = 0;
            enqueueDecrypt(ct, i);
            i++;
          }
        }
        if (pending.length >= maxInFlight) {
          controller.enqueue(await pending.shift());
        }
      }
    },
    async flush(controller) {
      while (pending.length > 0) {
        controller.enqueue(await pending.shift());
      }
      if (i !== limit) throw new Error('The download is truncated.');
    },
  });
}

// ---- Download ------------------------------------------------------------

const MAX_TRIES = 8;
const MAX_OFFLINE_TRIES = 20;
const MAX_429_TRIES = 2;
const MAX_RETRY_AFTER_S = 60;
const PROGRESS_RESET_BYTES = 64 * 1024;
const STALL_MS = 60_000;

const cancelled = () => new DOMException('Cancelled', 'AbortError');
const networkError = () => Object.assign(new Error('network'), { name: 'NetworkError' });

const wait = (ms, signal) =>
  new Promise((resolve) => {
    if (signal?.aborted) return resolve();
    const listenOnline = globalThis.navigator?.onLine === false && typeof globalThis.addEventListener === 'function';
    const done = () => {
      clearTimeout(timer);
      signal?.removeEventListener('abort', done);
      if (listenOnline) globalThis.removeEventListener('online', done);
      resolve();
    };
    const timer = setTimeout(done, ms);
    signal?.addEventListener('abort', done);
    if (listenOnline) globalThis.addEventListener('online', done);
  });

/** The server's short word for what went wrong, or undefined. */
export async function errorCode(res) {
  try {
    const body = await res.json();
    return typeof body?.error === 'string' ? body.error : undefined;
  } catch {
    return undefined;
  }
}

export function rangeMatches(res, r, ctSize) {
  return res.status === 206 && res.headers?.get?.('Content-Range') === `bytes ${r.byteStart}-${r.byteEnd}/${ctSize}`;
}

/**
 * Fetches a share's ciphertext, or one of its planRanges. When the connection drops, the body asks for the bytes
 * that are still missing and goes on, so the reader never notices. It gives up after MAX_TRIES in a row without
 * meaningful progress; tries while offline wait separately and wake on reconnect. Fails with a NetworkError, or
 * with the server's `status` and `code`. `token` tells a one-download link that this is still the same downloader.
 * @param {string} id
 * @param {number} ctSize
 * @param {{ range?: { byteStart: number, byteEnd: number }, token?: string | null, signal?: AbortSignal, sleep?: (ms: number, signal?: AbortSignal) => Promise<void>, stallMs?: number }} [options]
 */
export async function fetchPayload(id, ctSize, { range, token, signal, sleep = wait, stallMs = STALL_MS } = {}) {
  const streamCtrl = new AbortController();
  let ctrl = new AbortController(); // The request that is running now.
  let closed = false;
  let tries = 0;
  let offlineTries = 0;
  let rateLimits = 0;
  let sinceResume = 0;
  const onAbort = () => {
    streamCtrl.abort();
    ctrl.abort();
  };
  const detachSignal = () => signal?.removeEventListener('abort', onAbort);
  if (signal?.aborted) onAbort();
  else signal?.addEventListener('abort', onAbort, { once: true });

  function alive(promise, running = ctrl) {
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        running.abort();
        reject(cancelled());
      }, stallMs);
      promise.then(
        (v) => {
          clearTimeout(timer);
          resolve(v);
        },
        (e) => {
          clearTimeout(timer);
          reject(e);
        },
      );
    });
  }

  async function beforeRetry(error, retryAfter = 0) {
    if (closed || streamCtrl.signal.aborted) throw cancelled();
    const offline = !error.status && globalThis.navigator?.onLine === false;
    if (offline) {
      if (++offlineTries >= MAX_OFFLINE_TRIES) throw error;
      const backoff = Math.min(30_000, 1000 * 2 ** Math.min(5, offlineTries - 1)) * (0.5 + Math.random() / 2);
      await sleep(backoff, streamCtrl.signal);
    } else {
      if (retryAfter > MAX_RETRY_AFTER_S || (error.status === 429 && ++rateLimits > MAX_429_TRIES)) throw error;
      if (++tries >= MAX_TRIES) throw error;
      const backoff = Math.min(30_000, 1000 * 2 ** (tries - 1)) * (0.5 + Math.random() / 2);
      const jitter = range && retryAfter > 0 ? Math.floor(Math.random() * 1000) : 0;
      await sleep(Math.max(retryAfter * 1000 + jitter, backoff), streamCtrl.signal);
    }
    if (closed || streamCtrl.signal.aborted) throw cancelled();
  }

  async function request(r) {
    if (closed || streamCtrl.signal.aborted) throw cancelled();
    for (;;) {
      ctrl = new AbortController();
      let res;
      try {
        res = await alive(
          fetch(`/api/v3/files/${id}/payload`, {
            cache: 'no-store',
            headers: {
              ...(r && { Range: `bytes=${r.byteStart}-${r.byteEnd}` }),
              ...(token && { 'X-Odin-Download': token }),
            },
            signal: ctrl.signal,
          }),
          ctrl,
        );
      } catch {
        await beforeRetry(networkError());
        continue;
      }
      if (res.ok && res.body) return res;
      const code = await alive(errorCode(res), ctrl).catch(() => undefined);
      await res.body?.cancel().catch(() => {});
      const refused = Object.assign(new Error('http'), { status: res.status, ...(code && { code }) });
      // Someone else has a one-download link: say so now instead of waiting for them.
      if (code === 'in_use' || (res.status !== 429 && res.status < 500)) throw refused;
      const ra = Number(res.headers?.get?.('Retry-After'));
      await beforeRetry(refused, Number.isFinite(ra) && ra > 0 ? ra : 0);
    }
  }

  let first;
  try {
    first = await request(range);
  } catch (e) {
    detachSignal();
    throw e;
  }
  const partial = range !== undefined && rangeMatches(first, range, ctSize);
  const badInitial = first.status !== 200 && !partial;
  let at = partial ? range.byteStart : 0;
  const byteEnd = partial ? range.byteEnd : ctSize - 1;
  let reader = first.body.getReader();
  const body = new ReadableStream(
    {
      async pull(controller) {
        if (badInitial) {
          detachSignal();
          reader.cancel().catch(() => {});
          controller.error(networkError());
          return;
        }
        try {
          for (;;) {
            const piece = await alive(reader.read(), ctrl).catch(() => null);
            if (piece?.value?.length) {
              sinceResume += piece.value.length;
              if (sinceResume >= PROGRESS_RESET_BYTES) {
                tries = 0;
                offlineTries = 0;
                rateLimits = 0;
              }
              at += piece.value.length;
              return controller.enqueue(piece.value);
            }
            if (piece?.done === false) continue;
            if (at > byteEnd) {
              detachSignal();
              return controller.close();
            }
            const dropped = piece === null;
            reader.cancel().catch(() => {});
            await beforeRetry(networkError());
            const missing = at === 0 && !partial ? undefined : { byteStart: at, byteEnd };
            const res = await request(missing);
            sinceResume = 0;
            reader = res.body.getReader();
            const ok = missing ? rangeMatches(res, missing, ctSize) : res.status === 200;
            if (!ok) {
              reader.cancel().catch(() => {});
              if (!dropped) {
                detachSignal();
                return controller.close();
              }
              throw networkError();
            }
          }
        } catch (e) {
          detachSignal();
          if (!closed) controller.error(e);
        }
      },
      cancel() {
        closed = true;
        detachSignal();
        streamCtrl.abort();
        ctrl.abort();
        return reader.cancel().catch(() => {});
      },
    },
    { highWaterMark: 0 },
  );
  return { status: first.status, headers: first.headers, body };
}

/**
 * Computes the minimal v4 part-local byte ranges overlapping one file in a
 * raw-extent share (O(fileSize) selective download).
 */
export function planExtentFileRanges(file, plainSize, partSize = V4_PART_SIZE) {
  if (!file || !Number.isSafeInteger(file.offset) || file.offset < 0 || !Number.isSafeInteger(file.size) || file.size < 0) {
    throw new Error('The manifest is invalid.');
  }
  if (file.offset + file.size > plainSize) {
    throw new Error('The manifest is invalid.');
  }
  const totalChunks = chunkCount(plainSize);
  if (file.size === 0) {
    return { totalChunks, startChunk: 0, endChunk: 0, skipHead: 0, partRanges: [] };
  }
  const startChunk = Math.floor(file.offset / CHUNK_PT);
  const endChunk = Math.floor((file.offset + file.size - 1) / CHUNK_PT) + 1;
  const skipHead = file.offset - startChunk * CHUNK_PT;
  const ctTotal = ctLen(plainSize);
  const chunksPerPart = Math.floor(partSize / CHUNK_CT);
  if (chunksPerPart <= 0 || partSize % CHUNK_CT !== 0) {
    throw new RangeError('partSize');
  }
  const partRanges = [];
  for (let c = startChunk; c < endChunk; ) {
    const partIndex = Math.floor(c / chunksPerPart);
    const partStartChunk = partIndex * chunksPerPart;
    const sliceEndChunk = Math.min(endChunk, partStartChunk + chunksPerPart);
    const byteStart = (c - partStartChunk) * CHUNK_CT;
    const byteEnd =
      sliceEndChunk === totalChunks ? ctTotal - partIndex * partSize - 1 : (sliceEndChunk - partStartChunk) * CHUNK_CT - 1;
    partRanges.push({ partIndex, byteStart, byteEnd, startChunk: c, endChunk: sliceEndChunk });
    c = sliceEndChunk;
  }
  return { totalChunks, startChunk, endChunk, skipHead, partRanges };
}

async function fetchV4PartSlice(id, partIndex, { byteStart, byteEnd, token, signal } = {}) {
  for (let attempt = 0; ; attempt++) {
    if (signal?.aborted) throw cancelled();
    const headers = {};
    if (byteStart !== undefined && byteEnd !== undefined) headers.Range = `bytes=${byteStart}-${byteEnd}`;
    if (token) headers['X-Odin-Download'] = token;
    const res = await fetch(`/api/v4/shares/${id}/parts/${partIndex}`, { cache: 'no-store', headers, signal });
    if (res.status === 200 || res.status === 206) {
      return new Uint8Array(await res.arrayBuffer());
    }
    const code = await errorCode(res);
    if (res.status === 404 && code === 'part_pending' && attempt < 90) {
      await wait(1000, signal);
      continue;
    }
    throw Object.assign(new Error('http'), { status: res.status, ...(code && { code }) });
  }
}

/**
 * Fetches and authenticates ONLY the ciphertext chunks overlapping `file` in a
 * v4 raw-extent share, returning the exact file bytes as a Uint8Array.
 */
export async function fetchExtentFile(id, keys, info, manifest, file, { token, signal, onProgress } = {}) {
  const partSize = info.partSize || V4_PART_SIZE;
  const plan = planExtentFileRanges(file, manifest.size, partSize);
  if (file.size === 0) {
    onProgress?.(0);
    return new Uint8Array(0);
  }
  const out = new Uint8Array(file.size);
  let outPos = 0;
  let toSkip = plan.skipHead;
  let remaining = file.size;

  for (const pr of plan.partRanges) {
    const ctSlice = await fetchV4PartSlice(id, pr.partIndex, {
      byteStart: pr.byteStart,
      byteEnd: pr.byteEnd,
      token,
      signal,
    });
    const expectedLen = pr.byteEnd - pr.byteStart + 1;
    if (ctSlice.byteLength !== expectedLen) throw new Error('The file is truncated or damaged.');
    const decStream = new ReadableStream({
      start(c) {
        c.enqueue(ctSlice);
        c.close();
      },
    }).pipeThrough(
      decryptStream(keys, {
        ctSize: info.ctSize,
        plainSize: manifest.size,
        startChunk: pr.startChunk,
        endChunk: pr.endChunk,
      }),
    );
    const reader = decStream.getReader();
    for (;;) {
      const { done, value } = await reader.read();
      if (done) break;
      if (remaining <= 0) continue;
      let pos = 0;
      if (toSkip > 0) {
        if (toSkip >= value.byteLength) {
          toSkip -= value.byteLength;
          continue;
        }
        pos = toSkip;
        toSkip = 0;
      }
      const take = Math.min(remaining, value.byteLength - pos);
      if (take > 0) {
        out.set(value.subarray(pos, pos + take), outPos);
        outPos += take;
        remaining -= take;
        onProgress?.(outPos);
      }
    }
  }
  if (remaining !== 0) throw new Error('The file is truncated or damaged.');
  return out;
}

/** Streams decrypted v4 plaintext chunks directly into a WritableStream (O(1) RAM). */
export async function streamV4PlainToWriter(id, keys, info, manifest, writable, { token, signal, onProgress } = {}) {
  const partSize = info.partSize || V4_PART_SIZE;
  const partCount = info.partCount || Math.max(1, Math.ceil(info.ctSize / partSize));
  const chunksPerPart = Math.floor(partSize / CHUNK_CT);
  const totalChunks = chunkCount(manifest.size);
  const writer = writable.getWriter();
  let written = 0;
  try {
    for (let p = 0; p < partCount; p++) {
      const ctPart = await fetchV4PartSlice(id, p, { token, signal });
      const startChunk = p * chunksPerPart;
      const endChunk = Math.min(startChunk + chunksPerPart, totalChunks);
      const decStream = new ReadableStream({
        start(c) {
          c.enqueue(ctPart);
          c.close();
        },
      }).pipeThrough(
        decryptStream(keys, {
          ctSize: info.ctSize,
          plainSize: manifest.size,
          startChunk,
          endChunk,
        }),
      );
      const reader = decStream.getReader();
      for (;;) {
        const { done, value } = await reader.read();
        if (done) break;
        await writer.write(value);
        written += value.byteLength;
        onProgress?.(written);
      }
    }
    if (written !== manifest.size) throw new Error('The file is truncated or damaged.');
    await writer.close();
  } catch (e) {
    await writer.abort(e).catch(() => {});
    throw e;
  } finally {
    writer.releaseLock();
  }
}

/** Fetches and decrypts all parts of a v4 share into a contiguous Uint8Array. */
export async function fetchV4AllBytes(id, keys, info, manifest, { token, signal, onProgress } = {}) {
  const partSize = info.partSize || V4_PART_SIZE;
  const partCount = info.partCount || Math.max(1, Math.ceil(info.ctSize / partSize));
  const chunksPerPart = Math.floor(partSize / CHUNK_CT);
  const totalChunks = chunkCount(manifest.size);
  const out = new Uint8Array(manifest.size);
  let outPos = 0;
  for (let p = 0; p < partCount; p++) {
    const ctPart = await fetchV4PartSlice(id, p, { token, signal });
    const startChunk = p * chunksPerPart;
    const endChunk = Math.min(startChunk + chunksPerPart, totalChunks);
    const decStream = new ReadableStream({
      start(c) {
        c.enqueue(ctPart);
        c.close();
      },
    }).pipeThrough(
      decryptStream(keys, {
        ctSize: info.ctSize,
        plainSize: manifest.size,
        startChunk,
        endChunk,
      }),
    );
    const reader = decStream.getReader();
    for (;;) {
      const { done, value } = await reader.read();
      if (done) break;
      out.set(value, outPos);
      outPos += value.byteLength;
      onProgress?.(outPos);
    }
  }
  if (outPos !== manifest.size) throw new Error('The file is truncated or damaged.');
  return out;
}

let crcTable = null;
function crc32(bytes) {
  if (!crcTable) {
    crcTable = new Uint32Array(256);
    for (let i = 0; i < 256; i++) {
      let c = i;
      for (let k = 0; k < 8; k++) c = (c & 1) !== 0 ? 0xedb88320 ^ (c >>> 1) : c >>> 1;
      crcTable[i] = c >>> 0;
    }
  }
  let crc = 0xffffffff;
  for (let i = 0; i < bytes.byteLength; i++) crc = crcTable[(crc ^ bytes[i]) & 0xff] ^ (crc >>> 8);
  return (crc ^ 0xffffffff) >>> 0;
}

const ZIP_UNSAFE_CHARS = /[<>:"|?*\x00-\x1f\x7f-\x9f\u061c\u200b-\u200f\u2028-\u202e\u2066-\u2069\ufeff]/g;
const ZIP_WIN_RESERVED = /^(?:CON|PRN|AUX|NUL|COM[1-9\u00b9\u00b2\u00b3]|LPT[1-9\u00b9\u00b2\u00b3]|CONIN\$|CONOUT\$)(?:\s*\.|$)/i;

function sanitizeZipEntryPath(rawPath, usedLower) {
  const normalized = String(rawPath ?? 'file').replace(/\\/g, '/').replace(/^[A-Za-z]:/, '');
  const segs = [];
  for (const part of normalized.split('/')) {
    if (!part || part === '.' || part === '..') continue;
    let s = part.replace(ZIP_UNSAFE_CHARS, '_').trim().replace(/\.+$/, '').trim();
    if (!s || s === '.' || s === '..') s = 'file';
    if (ZIP_WIN_RESERVED.test(s)) s = `_${s}`;
    segs.push(s);
  }
  let clean = segs.length > 0 ? segs.join('/') : 'file';
  if (usedLower.has(clean.toLowerCase())) {
    const slash = clean.lastIndexOf('/');
    const dir = slash >= 0 ? clean.slice(0, slash + 1) : '';
    const base = slash >= 0 ? clean.slice(slash + 1) : clean;
    const dot = base.lastIndexOf('.');
    const stem = dot > 0 ? base.slice(0, dot) : base;
    const ext = dot > 0 ? base.slice(dot) : '';
    for (let n = 2; ; n++) {
      const alt = `${dir}${stem} (${n})${ext}`;
      if (!usedLower.has(alt.toLowerCase())) {
        clean = alt;
        break;
      }
    }
  }
  usedLower.add(clean.toLowerCase());
  return clean;
}

/**
 * Wraps decrypted v4 raw-extent files into a standard STORE `.zip` Blob on the
 * client side when the user chooses "Save all" in a browser.
 * Enforces strict Zip-Slip sanitization, offset/size bounds, and 32-bit ZIP limits.
 */
export function buildStoreZipBlob(files, plainBytes) {
  if (!Array.isArray(files) || files.length > 0xffff) {
    throw new Error('Too many files for browser zip archive.');
  }
  const te = new TextEncoder();
  const parts = [];
  const cdEntries = [];
  const usedLower = new Set();
  let offset = 0;
  for (const f of files) {
    if (
      !Number.isSafeInteger(f?.offset) ||
      !Number.isSafeInteger(f?.size) ||
      f.offset < 0 ||
      f.size < 0 ||
      f.offset + f.size > plainBytes.byteLength
    ) {
      throw new Error('The manifest is invalid.');
    }
    const cleanName = sanitizeZipEntryPath(f.path, usedLower);
    const nameBytes = te.encode(cleanName);
    if (nameBytes.byteLength > 0xffff) throw new Error('Filename too long for zip archive.');
    const data = plainBytes.subarray(f.offset, f.offset + f.size);
    if (offset > 0xffffffff || f.size > 0xffffffff) {
      throw new Error('Archive exceeds 4 GB browser zip limit.');
    }
    const crc = crc32(data);
    const lh = new Uint8Array(30 + nameBytes.byteLength);
    const lv = new DataView(lh.buffer);
    lv.setUint32(0, 0x04034b50, true);
    lv.setUint16(4, 20, true);
    lv.setUint16(6, 0x0800, true); // UTF-8 flag
    lv.setUint16(8, 0, true); // STORE
    lv.setUint32(14, crc, true);
    lv.setUint32(18, f.size, true);
    lv.setUint32(22, f.size, true);
    lv.setUint16(26, nameBytes.byteLength, true);
    lh.set(nameBytes, 30);
    parts.push(lh, data);

    const cd = new Uint8Array(46 + nameBytes.byteLength);
    const cv = new DataView(cd.buffer);
    cv.setUint32(0, 0x02014b50, true);
    cv.setUint16(4, 20, true);
    cv.setUint16(6, 20, true);
    cv.setUint16(8, 0x0800, true);
    cv.setUint16(10, 0, true);
    cv.setUint32(16, crc, true);
    cv.setUint32(20, f.size, true);
    cv.setUint32(24, f.size, true);
    cv.setUint16(28, nameBytes.byteLength, true);
    cv.setUint32(42, offset, true);
    cd.set(nameBytes, 46);
    cdEntries.push(cd);
    offset += lh.byteLength + data.byteLength;
    if (offset > 0xffffffff) throw new Error('Archive exceeds 4 GB browser zip limit.');
  }
  const cdOffset = offset;
  let cdSize = 0;
  for (const cd of cdEntries) {
    parts.push(cd);
    cdSize += cd.byteLength;
  }
  if (cdSize > 0xffffffff || cdOffset > 0xffffffff) {
    throw new Error('Archive exceeds 4 GB browser zip limit.');
  }
  const eocd = new Uint8Array(22);
  const ev = new DataView(eocd.buffer);
  ev.setUint32(0, 0x06054b50, true);
  ev.setUint16(8, files.length, true);
  ev.setUint16(10, files.length, true);
  ev.setUint32(12, cdSize, true);
  ev.setUint32(16, cdOffset, true);
  parts.push(eocd);
  return new Blob(parts, { type: 'application/zip' });
}
