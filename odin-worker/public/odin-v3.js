// Odin v3 codec. Plain ES module, WebCrypto only, no build step.
// Mirrors packages/odin_core/lib/src/odin_v3.dart and share_code.dart.
// Words codes also need Argon2id: /argon2.js (hash-wasm 4.12.0, MIT) sets
// globalThis.hashwasm; load it before using a words code.

import { WORDS } from './words.js';

export const CHUNK_PT = 1 << 20;
export const TAG_LEN = 16;
export const CHUNK_CT = CHUNK_PT + TAG_LEN;
export const PART_CHUNKS = 8;
export const PART_SIZE = CHUNK_CT * PART_CHUNKS;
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

/** Typed or pasted words to the canonical "a-b-c-d-e". */
function canonicalWords(input) {
  // Split before lowercasing: 'İ' lowercases to a plain 'i' in Dart but not here, so only ASCII letters count.
  const tokens = input
    .split(/[^A-Za-z]+/)
    .filter(Boolean)
    .map((t) => t.toLowerCase());
  if (tokens.length === 0) throw codeError('Type the 5 words, or paste the link.');
  if (tokens.length !== WORD_COUNT) throw codeError('A code is {count} words. This has {found}.', { count: WORD_COUNT, found: tokens.length });
  return tokens.map(word).join('-');
}

export const isWordsSecret = (secret) => secret.includes('-');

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
    const fragment = rest.slice(hash + 1).split(/\s/)[0];
    if (id === '') return { id: null, secret: canonicalWords(fragment) };
    return fromSymbols(normalize(id), normalize(fragment));
  }
  // v3 codes almost always have a digit; words never do.
  if (!/[0-9]/.test(input)) {
    try {
      return { id: null, secret: canonicalWords(input) };
    } catch (e) {
      // The rare all-letter v3 code: 28 symbols and no U. Five words with a slip each can also be 28
      // letters, so words get the first try.
      const letters = input.replace(/[^A-Za-z]/g, '');
      if (letters.length !== 28 || /u/i.test(letters)) throw e;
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
let argon2WorkerBroken = false;
let argon2Seq = 0;
let argon2IdleTimer = null;
const argon2Pending = new Map();

function argon2MainThread(words) {
  const argon2id = globalThis.hashwasm?.argon2id;
  if (!argon2id) return Promise.reject(new Error('This browser could not load the decrypter. Reload the page.'));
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
  if (typeof Worker !== 'function') return argon2MainThread(words);
  if (argon2WorkerCtor !== Worker) {
    argon2WorkerCtor = Worker;
    argon2WorkerBroken = false;
    if (argon2IdleTimer !== null) {
      clearTimeout(argon2IdleTimer);
      argon2IdleTimer = null;
    }
    if (argon2Worker) {
      argon2Worker.terminate();
      argon2Worker = null;
    }
  }
  if (argon2WorkerBroken) return argon2MainThread(words);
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
        argon2WorkerBroken = true;
        if (argon2Worker === w) argon2Worker = null;
        w.terminate();
        const inflight = [...argon2Pending.values()];
        argon2Pending.clear();
        for (const entry of inflight) {
          argon2MainThread(entry.words).then(entry.resolve, entry.reject);
        }
      };
      argon2Worker = w;
    } catch {
      argon2WorkerBroken = true;
      return argon2MainThread(words);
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
  const raw = isWordsSecret(secret) ? await wordsRoot(secret) : new TextEncoder().encode(secret);
  const ikm = await crypto.subtle.importKey('raw', raw, 'HKDF', false, ['deriveKey']);
  const derive = (info) =>
    crypto.subtle.deriveKey(
      { name: 'HKDF', hash: 'SHA-256', salt, info: new TextEncoder().encode(info) },
      ikm,
      { name: 'AES-GCM', length: 256 },
      false,
      ['encrypt', 'decrypt'],
    );
  return { manifest: await derive('odin/v3/manifest'), payload: await derive('odin/v3/payload') };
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
const STALL_MS = 60_000;

const cancelled = () => new DOMException('Cancelled', 'AbortError');
const networkError = () => Object.assign(new Error('network'), { name: 'NetworkError' });

const wait = (ms, signal) =>
  new Promise((resolve) => {
    const done = () => {
      clearTimeout(timer);
      signal?.removeEventListener('abort', done);
      resolve();
    };
    const timer = setTimeout(done, ms);
    signal?.addEventListener('abort', done);
  });

export function rangeMatches(res, r, ctSize) {
  return res.status === 206 && res.headers?.get?.('Content-Range') === `bytes ${r.byteStart}-${r.byteEnd}/${ctSize}`;
}

/**
 * Fetches a share's ciphertext, or one of its planRanges. When the connection drops, the body asks for the bytes
 * that are still missing and goes on, so the reader never notices. It gives up after MAX_TRIES in a row that bring
 * nothing; tries while the device is offline don't count. Fails with a NetworkError, or with the server's `status`.
 * @param {string} id
 * @param {number} ctSize
 * @param {{ range?: { byteStart: number, byteEnd: number }, signal?: AbortSignal, sleep?: (ms: number, signal?: AbortSignal) => Promise<void> }} [options]
 */
export async function fetchPayload(id, ctSize, { range, signal, sleep = wait } = {}) {
  let ctrl = new AbortController(); // The request that is running now.
  let closed = false;
  let tries = 0;
  signal?.addEventListener('abort', () => ctrl.abort(), { once: true });

  async function alive(promise) {
    const running = ctrl;
    const timer = setTimeout(() => running.abort(), STALL_MS);
    try {
      return await promise;
    } finally {
      clearTimeout(timer);
    }
  }

  async function beforeRetry(error, retryAfter = 0) {
    if (closed || signal?.aborted) throw cancelled();
    if (globalThis.navigator?.onLine !== false && ++tries >= MAX_TRIES) throw error;
    const backoff = Math.min(30_000, 1000 * 2 ** Math.max(0, tries - 1)) * (0.5 + Math.random() / 2);
    await sleep(Math.max(retryAfter * 1000, backoff), signal);
    if (closed || signal?.aborted) throw cancelled();
  }

  async function request(r) {
    if (signal?.aborted) throw cancelled();
    for (;;) {
      ctrl = new AbortController();
      let res;
      try {
        res = await alive(
          fetch(`/api/v3/files/${id}/payload`, {
            cache: 'no-store',
            headers: r ? { Range: `bytes=${r.byteStart}-${r.byteEnd}` } : {},
            signal: ctrl.signal,
          }),
        );
      } catch {
        await beforeRetry(networkError());
        continue;
      }
      if (res.ok && res.body) return res;
      await res.body?.cancel().catch(() => {});
      const refused = Object.assign(new Error('http'), { status: res.status });
      if (res.status !== 429 && res.status < 500) throw refused;
      await beforeRetry(refused, Number(res.headers.get('Retry-After')) || 0);
    }
  }

  const first = await request(range);
  const partial = range !== undefined && first.status === 206;
  let at = partial ? range.byteStart : 0;
  const byteEnd = partial ? range.byteEnd : ctSize - 1;
  let reader = first.body.getReader();
  const body = new ReadableStream(
    {
      async pull(controller) {
        for (;;) {
          const piece = await alive(reader.read()).catch(() => null);
          if (piece?.value) {
            tries = 0;
            at += piece.value.length;
            return controller.enqueue(piece.value);
          }
          if (at > byteEnd) return controller.close();
          reader.cancel().catch(() => {});
          await beforeRetry(networkError());
          const missing = { byteStart: at, byteEnd };
          const res = await request(missing);
          reader = res.body.getReader();
          if (!rangeMatches(res, missing, ctSize)) {
            // These are not the missing bytes. Ending here makes decryptStream report a truncated file.
            reader.cancel().catch(() => {});
            return controller.close();
          }
        }
      },
      cancel() {
        closed = true;
        ctrl.abort();
        return reader.cancel().catch(() => {});
      },
    },
    { highWaterMark: 0 },
  );
  return { status: first.status, headers: first.headers, body };
}
