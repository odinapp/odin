import { beforeAll, describe, it, expect } from 'vitest';
import vectors from '../../../packages/odin_core/test/vectors/v3.json';
import {
  CHUNK_PT,
  CHUNK_CT,
  PART_SIZE,
  MANIFEST_CT_MAX,
  ctLen,
  planRanges,
  parseShareCode,
  deriveKeys,
  openManifest,
  sealManifest,
  decryptStream,
} from '../../public/odin-v3.js';

const hex = (b: Uint8Array) => [...b].map((x) => x.toString(16).padStart(2, '0')).join('');
const unhex = (s: string) => new Uint8Array(s.match(/../g)!.map((h) => parseInt(h, 16)));
const sha256 = async (b: Uint8Array) => hex(new Uint8Array(await crypto.subtle.digest('SHA-256', b)));

const salt = unhex(vectors.salt);
const keys = await deriveKeys(vectors.secret, salt);

function plaintext(n: number) {
  const out = new Uint8Array(n);
  for (let j = 0; j < n; j++) out[j] = j % 251;
  return out;
}

function nonce(i: number, last: boolean) {
  const n = new Uint8Array(12);
  new DataView(n.buffer).setUint32(7, i); // 11-byte big-endian counter is bytes 0-10; i fits the low 4
  n[11] = last ? 1 : 0;
  return n;
}

// Test-only encryptor. WebCrypto returns ct || tag, the stored chunk layout.
async function encrypt(key: CryptoKey, plain: Uint8Array): Promise<Uint8Array> {
  const chunks = Math.max(1, Math.ceil(plain.length / CHUNK_PT));
  const parts: Uint8Array[] = [];
  for (let i = 0; i < chunks; i++) {
    const piece = plain.subarray(i * CHUNK_PT, (i + 1) * CHUNK_PT);
    const iv = nonce(i, i === chunks - 1);
    parts.push(new Uint8Array(await crypto.subtle.encrypt({ name: 'AES-GCM', iv }, key, piece)));
  }
  return concat(parts);
}

function concat(parts: Uint8Array[]): Uint8Array {
  const out = new Uint8Array(parts.reduce((n, p) => n + p.length, 0));
  let at = 0;
  for (const p of parts) (out.set(p, at), (at += p.length));
  return out;
}

type Opts = { ctSize: number; plainSize: number; startChunk?: number; endChunk?: number; concurrency?: number };

// Feeds `ct` in uneven pieces and returns the emitted chunks (rejects on stream error).
async function run(k: typeof keys, ct: Uint8Array, opts: Opts, sizes = [7, CHUNK_CT + 3]) {
  let at = 0;
  let s = 0;
  const src = new ReadableStream<Uint8Array>({
    pull(c) {
      if (at >= ct.length) return c.close();
      const n = sizes[s++ % sizes.length];
      c.enqueue(ct.subarray(at, at + n));
      at += n;
    },
  });
  const out: Uint8Array[] = [];
  const reader = src.pipeThrough(decryptStream(k, opts)).getReader();
  try {
    for (;;) {
      const { done, value } = await reader.read();
      if (done) return out;
      out.push(value);
    }
  } catch (e) {
    (e as { emitted?: number }).emitted = out.length;
    throw e;
  }
}

describe('constants', () => {
  it('match the vectors', () => {
    expect([CHUNK_PT, CHUNK_CT, PART_SIZE, MANIFEST_CT_MAX]).toEqual([
      vectors.constants.chunkPt,
      vectors.constants.chunkCt,
      vectors.constants.partSize,
      vectors.constants.manifestCtMax,
    ]);
  });
});

describe('parseShareCode', () => {
  for (const c of vectors.parse) {
    it(c.input, () => {
      if ('error' in c) expect(() => parseShareCode(c.input)).toThrow(Error);
      else expect(parseShareCode(c.input)).toEqual({ id: c.secret.includes('-') ? null : c.id, secret: c.secret });
    });
  }
});

describe('parseShareCode drops non-ASCII letters instead of uppercasing them', () => {
  it('matches Dart on ß, ı and ſ', () => {
    const typed = 'K7QM3XPA-7XK2-QF9M-PR4T-W8ZD-H3NV';
    expect(parseShareCode(`ß${typed}ıſ`)).toEqual({ id: 'K7QM3XPA', secret: '7XK2QF9MPR4TW8ZDH3NV' });
    for (const bad of [
      'K7QM3XPA-7XK2-QF9M-PR4T-W8ZD-H3Nı',
      'K7QM3XPA-7XK2-QF9M-PR4T-W8ZD-H3Nſ',
      'K7QM3XPA-7XK2-QF9M-PR4T-W8ZD-H3ß',
    ]) {
      expect(() => parseShareCode(bad), bad).toThrow(Error);
    }
  });
});

describe('keys and manifest', () => {
  it('derives the recorded keys', async () => {
    const ikm = await crypto.subtle.importKey('raw', new TextEncoder().encode(vectors.secret), 'HKDF', false, ['deriveBits']);
    const bits = async (info: string) =>
      hex(
        new Uint8Array(
          await crypto.subtle.deriveBits(
            { name: 'HKDF', hash: 'SHA-256', salt, info: new TextEncoder().encode(info) },
            ikm,
            256,
          ),
        ),
      );
    expect(await bits('odin/v3/manifest')).toBe(vectors.manifestKey);
    expect(await bits('odin/v3/payload')).toBe(vectors.payloadKey);
    expect(keys.payload.extractable).toBe(false);
  });

  it('opens and seals a manifest with the name and note exactly as Dart does', async () => {
    const { json, sealed } = vectors.manifestWithSender;
    expect(await openManifest(keys, unhex(sealed))).toEqual(JSON.parse(json));
    expect(await sealManifest(keys, JSON.parse(json))).toEqual(unhex(sealed));
  });

  it('opens the sealed manifest', async () => {
    const m = await openManifest(keys, unhex(vectors.manifest.sealed));
    expect(m).toEqual(JSON.parse(vectors.manifest.json));
  });

  it('rejects a wrong secret', async () => {
    const bad = await deriveKeys('0'.repeat(20), salt);
    await expect(openManifest(bad, unhex(vectors.manifest.sealed))).rejects.toThrow();
  });

  it('rejects JSON that is not an object, as Dart does', async () => {
    for (const json of ['5', 'null', '[]', '"x"']) {
      const sealed = new Uint8Array(
        await crypto.subtle.encrypt({ name: 'AES-GCM', iv: nonce(0, true) }, keys.manifest, new TextEncoder().encode(json)),
      );
      await expect(openManifest(keys, sealed), json).rejects.toThrow(/not valid JSON/);
    }
  });

  it('rejects a bad size', async () => {
    await expect(openManifest(keys, new Uint8Array(15))).rejects.toThrow();
  });
});

describe('payload vectors', { timeout: 30000 }, () => {
  for (const v of vectors.payloads) {
    it(`size ${v.size}`, async () => {
      const plain = plaintext(v.size);
      const ct = await encrypt(keys.payload, plain);
      expect(ctLen(v.size)).toBe(v.ctLen);
      expect(ct.length).toBe(v.ctLen);
      expect(await sha256(ct)).toBe(v.sha256);
      expect(hex(ct.subarray(Math.min(CHUNK_CT, ct.length) - 16, Math.min(CHUNK_CT, ct.length)))).toBe(v.firstTag);
      expect(hex(ct.subarray(ct.length - 16))).toBe(v.lastTag);
      if ('ctHex' in v) expect(hex(ct)).toBe(v.ctHex);

      const out = await run(keys, ct, { ctSize: v.ctLen, plainSize: v.size });
      expect(await sha256(concat(out))).toBe(await sha256(plain));
    });
  }
});

describe('negative cases', { timeout: 30000 }, () => {
  const size = 8388613; // 9 chunks, the last one short
  const opts = { ctSize: ctLen(size), plainSize: size };
  let ct: Uint8Array;
  const mutate = (f: (b: Uint8Array) => void) => {
    const c = ct.slice();
    f(c);
    return c;
  };
  beforeAll(async () => {
    ct = await encrypt(keys.payload, plaintext(size));
  });

  it('dropped last chunk', async () => {
    const short = ct.subarray(0, ct.length - (ct.length - 8 * CHUNK_CT));
    await expect(run(keys, short, opts)).rejects.toThrow(/truncated/);
  });

  it('dropped last chunk with the size rewritten to match', async () => {
    const short = ct.subarray(0, 8 * CHUNK_CT);
    await expect(run(keys, short, { ctSize: short.length, plainSize: 8 * CHUNK_PT })).rejects.toThrow(/authentication/);
  });

  it('swapped chunks 0 and 1', async () => {
    const bad = mutate((c) => {
      const a = c.slice(0, CHUNK_CT);
      c.copyWithin(0, CHUNK_CT, 2 * CHUNK_CT);
      c.set(a, CHUNK_CT);
    });
    const err = await run(keys, bad, opts).catch((e) => e);
    expect(err).toBeInstanceOf(Error);
    expect(err.emitted).toBe(0);
  });

  it('flipped tag bit emits nothing from that chunk', async () => {
    const bad = mutate((c) => (c[3 * CHUNK_CT - 1] ^= 1)); // tag of chunk 2
    const err = await run(keys, bad, opts).catch((e) => e);
    expect(err.message).toMatch(/authentication/);
    expect(err.emitted).toBe(2);
  });

  it('wrong secret', async () => {
    const bad = await deriveKeys('0'.repeat(20), salt);
    await expect(run(bad, ct, opts)).rejects.toThrow(/authentication/);
  });

  it('one trailing byte', async () => {
    const more = concat([ct, new Uint8Array(1)]);
    await expect(run(keys, more, opts)).rejects.toThrow(/Trailing/);
  });

  it('ctSize that does not match plainSize', () => {
    expect(() => decryptStream(keys, { ctSize: ctLen(size) + 1, plainSize: size })).toThrow();
    expect(() => decryptStream(keys, { ctSize: ctLen(size), plainSize: size + CHUNK_PT })).toThrow();
  });
});

describe('startChunk resume', { timeout: 30000 }, () => {
  it('decrypts from chunk 3', async () => {
    const size = 8388613;
    const plain = plaintext(size);
    const ct = await encrypt(keys.payload, plain);
    const out = await run(keys, ct.subarray(3 * CHUNK_CT), { ctSize: ct.length, plainSize: size, startChunk: 3 });
    expect(await sha256(concat(out))).toBe(await sha256(plain.subarray(3 * CHUNK_PT)));
  });

  it('rejects an out-of-range startChunk', () => {
    expect(() => decryptStream(keys, { ctSize: 16, plainSize: 0, startChunk: 1 })).toThrow();
  });

  it('supports bounded [startChunk, endChunk) ranges and planRanges for 4-way parallel decrypt', async () => {
    const size = 16 * CHUNK_PT + 1234; // 17 chunks (last chunk short)
    const plain = plaintext(size);
    const ct = await encrypt(keys.payload, plain);
    const ranges = planRanges(ct.length, size, 4);
    expect(ranges).toHaveLength(4);
    expect(ranges[0].byteStart).toBe(0);
    expect(ranges.at(-1)!.byteEnd).toBe(ct.length - 1);
    for (let r = 1; r < ranges.length; r++) {
      expect(ranges[r].startChunk).toBe(ranges[r - 1].endChunk);
      expect(ranges[r].byteStart).toBe(ranges[r - 1].byteEnd + 1);
    }

    const decryptedParts = await Promise.all(
      ranges.map((r) =>
        run(keys, ct.subarray(r.byteStart, r.byteEnd + 1), {
          ctSize: ct.length,
          plainSize: size,
          startChunk: r.startChunk,
          endChunk: r.endChunk,
        }),
      ),
    );
    expect(await sha256(concat(decryptedParts.flat()))).toBe(await sha256(plain));

    // Trailing byte or truncation inside a bounded range fails cleanly.
    const r0 = ranges[0];
    const r0Ct = ct.subarray(r0.byteStart, r0.byteEnd + 1);
    await expect(
      run(keys, concat([r0Ct, new Uint8Array(1)]), {
        ctSize: ct.length,
        plainSize: size,
        startChunk: r0.startChunk,
        endChunk: r0.endChunk,
      }),
    ).rejects.toThrow(/Trailing/);
    await expect(
      run(keys, r0Ct.subarray(0, r0Ct.length - 1), {
        ctSize: ct.length,
        plainSize: size,
        startChunk: r0.startChunk,
        endChunk: r0.endChunk,
      }),
    ).rejects.toThrow(/truncated/);
    expect(() => decryptStream(keys, { ctSize: ct.length, plainSize: size, startChunk: 4, endChunk: 4 })).toThrow(RangeError);
    expect(() => decryptStream(keys, { ctSize: ct.length, plainSize: size, startChunk: 0, endChunk: 18 })).toThrow(RangeError);
  });

  it('pipelined decryptStream (>6 chunks) preserves exact chunk ordering and auth failure cutoff', async () => {
    const size = 14 * CHUNK_PT + 77; // 15 chunks
    const plain = plaintext(size);
    const ct = await encrypt(keys.payload, plain);
    const ok = await run(keys, ct, { ctSize: ct.length, plainSize: size }, [65536]);
    expect(await sha256(concat(ok))).toBe(await sha256(plain));

    // Swapped chunks 0 and 1 emit 0 chunks even when 6 chunks are pipelined in flight.
    const swapped = ct.slice();
    const c0 = swapped.slice(0, CHUNK_CT);
    swapped.copyWithin(0, CHUNK_CT, 2 * CHUNK_CT);
    swapped.set(c0, CHUNK_CT);
    const err0 = await run(keys, swapped, { ctSize: ct.length, plainSize: size }, [CHUNK_CT]).catch((e) => e);
    expect(err0.message).toMatch(/authentication/);
    expect(err0.emitted).toBe(0);

    // Flipped tag on chunk 10 emits chunks 0..9 and stops before chunk 10.
    const bad10 = ct.slice();
    bad10[11 * CHUNK_CT - 1] ^= 1;
    const err10 = await run(keys, bad10, { ctSize: ct.length, plainSize: size }, [CHUNK_CT]).catch((e) => e);
    expect(err10.message).toMatch(/authentication/);
    expect(err10.emitted).toBe(10);
  });

  it('pipeThrough().pipeTo() aborts the sink and rejects on auth failure, trailing bytes, truncation and cancel', async () => {
    const size = 8 * CHUNK_PT + 100; // 9 chunks (> concurrency=6)
    const ct = await encrypt(keys.payload, plaintext(size));
    const opts = { ctSize: ct.length, plainSize: size };

    const pipe = async (
      bytes: Uint8Array,
      pieceSize: number,
      { signal, onWrite }: { signal?: AbortSignal; onWrite?: (n: number) => void } = {},
    ) => {
      let at = 0;
      const src = new ReadableStream<Uint8Array>({
        pull(c) {
          if (at >= bytes.length) return c.close();
          c.enqueue(bytes.subarray(at, at + pieceSize));
          at += pieceSize;
        },
      });
      let written = 0;
      let closed = false;
      let aborted: unknown = null;
      const sink = new WritableStream<Uint8Array>({
        write() {
          written++;
          onWrite?.(written);
        },
        close() {
          closed = true;
        },
        abort(reason) {
          aborted = reason;
        },
      });
      const err = await src
        .pipeThrough(decryptStream(keys, opts))
        .pipeTo(sink, signal ? { signal } : undefined)
        .then(
          () => null,
          (e) => e,
        );
      return { err, written, closed, aborted };
    };

    // Auth failure in transform (chunk 2 of 9): only chunks 0..1 reach the sink.
    const bad2 = ct.slice();
    bad2[3 * CHUNK_CT - 1] ^= 1;
    const r2 = await pipe(bad2, CHUNK_CT);
    expect(r2.err).toBeInstanceOf(Error);
    expect((r2.err as Error).message).toMatch(/authentication/);
    expect(r2.written).toBe(2);
    expect(r2.closed).toBe(false);
    expect(r2.aborted).toBe(r2.err);

    // Auth failure in flush (final chunk 8): chunk 8 is never emitted and the sink is aborted.
    const badLast = ct.slice();
    badLast[badLast.length - 1] ^= 1;
    const rLast = await pipe(badLast, CHUNK_CT);
    expect((rLast.err as Error).message).toMatch(/authentication/);
    expect(rLast.written).toBeLessThanOrEqual(8);
    expect(rLast.closed).toBe(false);
    expect(rLast.aborted).toBe(rLast.err);

    // Trailing byte (separate piece) and truncation both reject pipeTo and abort the sink.
    const rTrail = await pipe(concat([ct, new Uint8Array(1)]), CHUNK_CT);
    expect((rTrail.err as Error).message).toMatch(/Trailing/);
    expect(rTrail.closed).toBe(false);

    const rTrunc = await pipe(ct.subarray(0, ct.length - 1), CHUNK_CT);
    expect((rTrunc.err as Error).message).toMatch(/truncated/);
    expect(rTrunc.closed).toBe(false);

    // Aborting mid-stream after chunk 0 (while chunks 1..6 are pipelined, including corrupted tags)
    // rejects with AbortError without unhandled rejections from the in-flight decrypts.
    const ac = new AbortController();
    const badLater = ct.slice();
    badLater[3 * CHUNK_CT - 1] ^= 1;
    badLater[4 * CHUNK_CT - 1] ^= 1;
    const rAbort = await pipe(badLater, CHUNK_CT, {
      signal: ac.signal,
      onWrite: (n) => {
        if (n === 1) ac.abort(new DOMException('Cancelled', 'AbortError'));
      },
    });
    expect((rAbort.err as Error).name).toBe('AbortError');
    expect(rAbort.written).toBe(1);
    expect(rAbort.closed).toBe(false);
  });

  it('direct writable writer.write() rejects on a transform failure (WHATWG Streams contract)', async () => {
    const plain = new TextEncoder().encode('hello');
    const ct = await encrypt(keys.payload, plain);
    const ts = decryptStream(keys, { ctSize: ct.length, plainSize: plain.length });
    const reader = ts.readable.getReader();
    const readP = reader.read().catch((e) => e);
    const writer = ts.writable.getWriter();

    // Trailing byte triggers a transform error on the first write; writer.write() itself must reject.
    await expect(writer.write(concat([ct, new Uint8Array(1)]))).rejects.toThrow(/Trailing/);
    expect(await readP).toBeInstanceOf(Error);
    expect((await readP).message).toMatch(/Trailing/);
  });
});
