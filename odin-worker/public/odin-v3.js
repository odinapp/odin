// Odin v3 decrypt-side codec. Plain ES module, WebCrypto only, no build step.
// Mirrors packages/odin_core/lib/src/odin_v3.dart and share_code.dart.

export const CHUNK_PT = 1 << 20;
export const TAG_LEN = 16;
export const CHUNK_CT = CHUNK_PT + TAG_LEN;
export const PART_CHUNKS = 8;
export const PART_SIZE = CHUNK_CT * PART_CHUNKS;
export const MANIFEST_CT_MAX = 65536;

const chunkCount = (plainLen) => Math.max(1, Math.ceil(plainLen / CHUNK_PT));

export function ctLen(plainLen) {
  if (!Number.isSafeInteger(plainLen) || plainLen < 0) throw new RangeError('plainLen');
  const ct = plainLen + TAG_LEN * chunkCount(plainLen);
  if (!Number.isSafeInteger(ct)) throw new RangeError('plainLen');
  return ct;
}

// ---- Share code ----------------------------------------------------------

function normalize(s) {
  // Strip before uppercasing: 'ß' and 'ı' uppercase into ASCII letters, and
  // Dart and JavaScript disagree on which ones do.
  const out = s
    .replace(/[^0-9A-Za-z]/g, '')
    .toUpperCase()
    .replace(/O/g, '0')
    .replace(/[IL]/g, '1');
  if (out.includes('U')) throw new Error('Codes never contain the letter U.');
  return out;
}

function fromSymbols(id, secret) {
  if (id.length !== 8 || secret.length !== 20) throw new Error('That link is not valid.');
  return { id, secret };
}

/** Accepts a share link or a typed code. Returns {id, secret}. */
export function parseShareCode(input) {
  const at = input.indexOf('/d/');
  if (at >= 0) {
    const rest = input.slice(at + 3).trim();
    const hash = rest.indexOf('#');
    if (hash < 0) throw new Error('That link is missing its secret.');
    const id = rest.slice(0, hash).split(/[/?]/)[0];
    return fromSymbols(normalize(id), normalize(rest.slice(hash + 1)));
  }
  const symbols = normalize(input);
  if (symbols.length !== 28) throw new Error('A code has 28 letters and numbers.');
  return fromSymbols(symbols.slice(0, 8), symbols.slice(8));
}

// ---- Keys ----------------------------------------------------------------

/** HKDF-SHA256 -> non-extractable AES-256-GCM keys {manifest, payload}. */
export async function deriveKeys(secret, salt) {
  if (salt.length !== 16) throw new RangeError('salt must be 16 bytes');
  const ikm = await crypto.subtle.importKey('raw', new TextEncoder().encode(secret), 'HKDF', false, ['deriveKey']);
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
 * Starts at chunk `startChunk` for a ranged resume. A chunk is emitted only
 * after its tag verifies; any failure errors the stream, and the caller must
 * discard what it already wrote.
 */
export function decryptStream(keys, { ctSize, plainSize, startChunk = 0 }) {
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
  const lastLen = ctSize - (chunks - 1) * CHUNK_CT;
  const buf = new Uint8Array(CHUNK_CT);
  let fill = 0;
  let i = startChunk;
  return new TransformStream({
    async transform(piece, controller) {
      for (let at = 0; at < piece.length; ) {
        if (i === chunks) throw new Error('Trailing bytes after the final chunk.');
        const want = (i === chunks - 1 ? lastLen : CHUNK_CT) - fill;
        const take = Math.min(want, piece.length - at);
        buf.set(piece.subarray(at, at + take), fill);
        fill += take;
        at += take;
        if (take === want) {
          controller.enqueue(await open(keys.payload, buf.subarray(0, fill), i, i === chunks - 1));
          fill = 0;
          i++;
        }
      }
    },
    flush() {
      if (i !== chunks) throw new Error('The download is truncated.');
    },
  });
}
