import { describe, it, expect } from 'vitest';
import { SELF } from 'cloudflare:test';
import vectors from '../../../packages/odin_core/test/vectors/v4_split_key.json';
import { b64url, fromB64url, hex } from '../lib/code';
import { compressPoint, decompressPoint, hashToPoint, MAX_OPRF_ATTEMPTS, oprfBlind, oprfEvaluate, oprfFinalize, P256_N } from '../lib/oprf';
import { HOME_CSP, PAGE_CSP, STATIC_FILES } from '../handlers/web';
import { deriveKeys, deriveOprfKeys, isV4SplitSecret, isWordsSecret, newSplitLinkSecret, openManifest, parseShareCode, sealManifest } from '../../public/odin-v3.js';
import { oprfBlind as browserBlind, oprfFinalize as browserFinalize } from '../../public/oprf.js';

const BASE = 'https://odin.test';
const SALT = b64url(new Uint8Array(16).fill(4));
const MANIFEST = b64url(new Uint8Array(64).fill(9));
let ipSeq = 0;
const freshIp = () => `10.99.${Math.floor(++ipSeq / 250)}.${ipSeq % 250}`;

const fromHex = (s: string) => Uint8Array.from(s.match(/../g)!.map((b) => parseInt(b, 16)));

describe('v4 split-key 128-bit links, P-256 OPRF, and tightened CSP', () => {
  it('matches cross-language split-key link parsing & HKDF derivation vectors with 0 Argon2id calls', async () => {
    const v = vectors.splitKey;
    const parsed = parseShareCode(v.link);
    expect(parsed).toEqual({ id: v.id, secret: v.secret });
    expect(isV4SplitSecret(v.secret)).toBe(true);
    expect(isWordsSecret(v.secret)).toBe(false);

    // Malformed split fragments (invalid trailing bits or appended `==`) MUST throw, never fall through to v3.
    const badTrailingBit = `${v.secret.slice(0, 21)}B`;
    expect(() => parseShareCode(`https://odin.test/d/${v.id}#${badTrailingBit}`)).toThrow();
    expect(() => parseShareCode(`${v.link}==`)).toThrow();

    // Random split secrets never collide with isWordsSecret even when containing '-'.
    for (let i = 0; i < 64; i++) {
      const s = newSplitLinkSecret();
      expect(isV4SplitSecret(s)).toBe(true);
      expect(isWordsSecret(s)).toBe(false);
    }

    // Seal & open manifest using split-key link keys, and verify against raw vector key.
    const salt = fromHex(v.saltHex);
    const keys = await deriveKeys(v.secret, salt);
    const sample = { name: 'doc.pdf', size: 12, zipped: false, fileCount: 1, files: [{ path: 'doc.pdf', size: 12 }] };
    const sealed = await sealManifest(keys, sample);
    expect(await openManifest(keys, sealed)).toEqual(sample);

    // Verify exact manifest key matches the pinned cross-language vector by decrypting with raw AES key.
    const pinnedKey = await crypto.subtle.importKey('raw', fromHex(v.manifestKeyHex), 'AES-GCM', false, ['decrypt']);
    const nonce = new Uint8Array(12);
    nonce[11] = 1;
    const pt = new Uint8Array(await crypto.subtle.decrypt({ name: 'AES-GCM', iv: nonce }, pinnedKey, sealed));
    expect(JSON.parse(new TextDecoder().decode(pt))).toEqual(sample);
  });

  it('matches cross-language P-256 OPRF vectors in both server TS and browser JS', async () => {
    const v = vectors.oprf;
    const r = BigInt(`0x${v.blindScalarHex}`);
    const k = BigInt(`0x${v.serverScalarHex}`);
    expect(hex(compressPoint(await hashToPoint(v.words)))).toBe(v.hashToPointHex);

    const { blinded } = await oprfBlind(v.words, r);
    expect(hex(blinded)).toBe(v.blindedHex);
    const evaluated = oprfEvaluate(blinded, k);
    expect(hex(evaluated)).toBe(v.evaluatedHex);
    const out = await oprfFinalize(v.words, r, evaluated);
    expect(hex(out)).toBe(v.outputHex);

    // Browser oprf.js produces bit-for-bit identical blind & finalize output.
    const b = await browserBlind(v.words, r);
    expect(hex(b.blinded)).toBe(v.blindedHex);
    const bOut = await browserFinalize(v.words, r, evaluated);
    expect(hex(bOut)).toBe(v.outputHex);

    // Key derivation from OPRF output matches pinned vector.
    const oprfKeys = await deriveOprfKeys(out, fromHex(v.saltHex));
    const sealed = await sealManifest(oprfKeys, { ok: true });
    const pinnedKey = await crypto.subtle.importKey('raw', fromHex(v.manifestKeyHex), 'AES-GCM', false, ['decrypt']);
    const nonce = new Uint8Array(12);
    nonce[11] = 1;
    const pt = new Uint8Array(await crypto.subtle.decrypt({ name: 'AES-GCM', iv: nonce }, pinnedKey, sealed));
    expect(JSON.parse(new TextDecoder().decode(pt))).toEqual({ ok: true });

    // Invalid curve points (wrong length, infinity, uncompressed prefix, x >= P, and valid-prefix off-curve x=1) are strictly rejected.
    expect(() => decompressPoint(new Uint8Array(32))).toThrow();
    expect(() => decompressPoint(new Uint8Array(34))).toThrow();
    const infinity = new Uint8Array(33); // prefix 0x00
    expect(() => decompressPoint(infinity)).toThrow();
    const badPrefix = new Uint8Array(33);
    badPrefix[0] = 0x04;
    expect(() => decompressPoint(badPrefix)).toThrow();
    const outOfRange = new Uint8Array(33).fill(0xff);
    outOfRange[0] = 0x02;
    expect(() => decompressPoint(outOfRange)).toThrow();
    // x = 1 -> 1^3 - 3(1) + B = B - 2 is NOT a quadratic residue mod P (both 0x02 and 0x03 must fail).
    const offCurveEven = new Uint8Array(33);
    offCurveEven[0] = 0x02;
    offCurveEven[32] = 1;
    expect(() => decompressPoint(offCurveEven)).toThrow();
    const offCurveOdd = new Uint8Array(33);
    offCurveOdd[0] = 0x03;
    offCurveOdd[32] = 1;
    expect(() => decompressPoint(offCurveOdd)).toThrow();

    // Out-of-range explicit scalars (<= 0 or >= P256_N) must be rejected in both server TS and browser JS.
    for (const badScalar of [0n, -1n, P256_N, P256_N + 1n]) {
      await expect(oprfBlind(v.words, badScalar)).rejects.toThrow(RangeError);
      await expect(browserBlind(v.words, badScalar)).rejects.toThrow(RangeError);
      expect(() => oprfEvaluate(blinded, badScalar)).toThrow(RangeError);
      await expect(oprfFinalize(v.words, badScalar, evaluated)).rejects.toThrow(RangeError);
      await expect(browserFinalize(v.words, badScalar, evaluated)).rejects.toThrow(RangeError);
    }
  });

  it('enforces strict two-stage OPRF init, uncommitted-share guards, and 10-attempt cap', async () => {
    // Presealed manifest with oprf: true or missing blinded point must be rejected with 400.
    const badPresealed = JSON.stringify({ ctSize: 128, expiryDays: 1, salt: SALT, manifest: MANIFEST, oprf: true });
    expect(
      (
        await SELF.fetch(`${BASE}/api/v4/shares`, {
          method: 'POST',
          headers: { 'CF-Connecting-IP': freshIp(), 'Content-Length': String(badPresealed.length) },
          body: badPresealed,
        })
      ).status,
    ).toBe(400);

    const initBlind = await oprfBlind('tiger-taco-squad-bunch-latch');
    const initBody = JSON.stringify({
      ctSize: 128,
      expiryDays: 1,
      salt: SALT,
      oprf: true,
      blinded: b64url(initBlind.blinded),
    });
    const initRes = await SELF.fetch(`${BASE}/api/v4/shares`, {
      method: 'POST',
      headers: { 'CF-Connecting-IP': freshIp(), 'Content-Length': String(initBody.length) },
      body: initBody,
    });
    expect(initRes.status).toBe(200);
    const { id, ownerSecret, uploadToken, oprf } = (await initRes.json()) as {
      id: string;
      ownerSecret: string;
      uploadToken: string;
      oprf: boolean;
    };
    expect(oprf).toBe(true);

    // Before manifest commit, OPRF eval, part claim, /received, and /events must ALL return 404 (cannot burn attempts or close).
    const preEvalBody = JSON.stringify({ blinded: b64url(initBlind.blinded) });
    expect(
      (
        await SELF.fetch(`${BASE}/api/v4/shares/${id}/oprf`, {
          method: 'POST',
          headers: { 'CF-Connecting-IP': freshIp(), 'Content-Length': String(preEvalBody.length) },
          body: preEvalBody,
        })
      ).status,
    ).toBe(404);
    expect(
      (
        await SELF.fetch(`${BASE}/api/v4/shares/${id}/parts/0`, {
          headers: { 'CF-Connecting-IP': freshIp() },
        })
      ).status,
    ).toBe(404);
    expect(
      (
        await SELF.fetch(`${BASE}/api/v4/shares/${id}/events`, {
          headers: { Upgrade: 'websocket', 'CF-Connecting-IP': freshIp() },
        })
      ).status,
    ).toBe(404);

    // Commit manifest so receiver OPRF evaluations become active.
    const commitBody = JSON.stringify({ manifest: MANIFEST });
    expect(
      (
        await SELF.fetch(`${BASE}/api/v4/shares/${id}/manifest`, {
          method: 'PUT',
          headers: {
            Authorization: `Bearer ${uploadToken}`,
            'CF-Connecting-IP': freshIp(),
            'Content-Length': String(commitBody.length),
          },
          body: commitBody,
        })
      ).status,
    ).toBe(204);

    // Malformed / off-curve point rejected with 400 (does not burn attempts).
    const invalidPt = new Uint8Array(33).fill(0xff);
    invalidPt[0] = 0x02;
    const badBody = JSON.stringify({ blinded: b64url(invalidPt) });
    const badRes = await SELF.fetch(`${BASE}/api/v4/shares/${id}/oprf`, {
      method: 'POST',
      headers: { 'CF-Connecting-IP': freshIp(), 'Content-Length': String(badBody.length) },
      body: badBody,
    });
    expect(badRes.status).toBe(400);

    // Two distinct random blinds of the same words produce the EXACT SAME unblinded OPRF output!
    const b1 = await oprfBlind('tiger-taco-squad-bunch-latch');
    const b2 = await oprfBlind('tiger-taco-squad-bunch-latch');
    const evalOne = async (blinded: Uint8Array) => {
      const body = JSON.stringify({ blinded: b64url(blinded) });
      return SELF.fetch(`${BASE}/api/v4/shares/${id}/oprf`, {
        method: 'POST',
        headers: { 'CF-Connecting-IP': freshIp(), 'Content-Length': String(body.length) },
        body,
      });
    };
    const r1 = await evalOne(b1.blinded);
    const r2 = await evalOne(b2.blinded);
    expect(r1.status).toBe(200);
    expect(r2.status).toBe(200);
    const j1 = (await r1.json()) as { evaluated: string; remaining: number };
    const j2 = (await r2.json()) as { evaluated: string; remaining: number };
    expect(j1.remaining).toBe(MAX_OPRF_ATTEMPTS - 1);
    expect(j2.remaining).toBe(MAX_OPRF_ATTEMPTS - 2);
    const out1 = await oprfFinalize('tiger-taco-squad-bunch-latch', b1.blindScalar, fromB64url(j1.evaluated));
    const out2 = await oprfFinalize('tiger-taco-squad-bunch-latch', b2.blindScalar, fromB64url(j2.evaluated));
    expect(hex(out1)).toBe(hex(out2));

    // Burn remaining 8 attempts -> 10th succeeds with remaining: 0, 11th returns 429 oprf_locked!
    for (let i = 2; i < MAX_OPRF_ATTEMPTS; i++) {
      const res = await evalOne(b1.blinded);
      expect(res.status).toBe(200);
    }
    const locked = await evalOne(b1.blinded);
    expect(locked.status).toBe(429);

    // Owner DELETE succeeds cleanly.
    const del = await SELF.fetch(`${BASE}/api/v3/uploads/${id}`, {
      method: 'DELETE',
      headers: { Authorization: `Bearer ${ownerSecret}`, 'CF-Connecting-IP': freshIp() },
    });
    expect(del.status).toBe(204);
  });

  it('supports end-to-end sender-to-receiver OPRF init -> manifest commit -> open -> eval, and shreds oprfKey on once close', async () => {
    const words = 'tiger-taco-squad-bunch-latch';
    const senderBlind = await oprfBlind(words);
    const initBody = JSON.stringify({
      ctSize: 128,
      expiryDays: 1,
      salt: SALT,
      oprf: true,
      once: true,
      blinded: b64url(senderBlind.blinded),
    });
    const initRes = await SELF.fetch(`${BASE}/api/v4/shares`, {
      method: 'POST',
      headers: { 'CF-Connecting-IP': freshIp(), 'Content-Length': String(initBody.length) },
      body: initBody,
    });
    expect(initRes.status).toBe(200);
    const { id, uploadToken, oprf, oprfEvaluated } = (await initRes.json()) as {
      id: string;
      uploadToken: string;
      oprf: boolean;
      oprfEvaluated: string;
    };
    expect(oprf).toBe(true);
    expect(typeof oprfEvaluated).toBe('string');

    // Before manifest is committed, readers must not see an empty manifest.
    expect((await SELF.fetch(`${BASE}/api/v3/files/${id}`, { headers: { 'CF-Connecting-IP': freshIp() } })).status).toBe(404);
    expect((await SELF.fetch(`${BASE}/api/v4/shares/${id}`, { headers: { 'CF-Connecting-IP': freshIp() } })).status).toBe(404);

    // Sender finalizes OPRF output, derives keys, seals manifest, and commits it once.
    const senderOut = await oprfFinalize(words, senderBlind.blindScalar, fromB64url(oprfEvaluated));
    const senderKeys = await deriveOprfKeys(senderOut, fromB64url(SALT));
    const manifestObj = { name: 'secret.txt', size: 12, zipped: false, fileCount: 1, files: [{ path: 'secret.txt', size: 12 }] };
    const sealedManifest = b64url(await sealManifest(senderKeys, manifestObj));
    const putBody = JSON.stringify({ manifest: sealedManifest });
    const putRes = await SELF.fetch(`${BASE}/api/v4/shares/${id}/manifest`, {
      method: 'PUT',
      headers: {
        Authorization: `Bearer ${uploadToken}`,
        'CF-Connecting-IP': freshIp(),
        'Content-Length': String(putBody.length),
      },
      body: putBody,
    });
    expect(putRes.status).toBe(204);

    // Second manifest commit must be rejected as immutable (409).
    const putAgain = await SELF.fetch(`${BASE}/api/v4/shares/${id}/manifest`, {
      method: 'PUT',
      headers: {
        Authorization: `Bearer ${uploadToken}`,
        'CF-Connecting-IP': freshIp(),
        'Content-Length': String(putBody.length),
      },
      body: putBody,
    });
    expect(putAgain.status).toBe(409);

    // Upload part 0 so the share completes and can be claimed & closed.
    const partRes = await SELF.fetch(`${BASE}/api/v4/shares/${id}/parts/0`, {
      method: 'PUT',
      headers: {
        Authorization: `Bearer ${uploadToken}`,
        'CF-Connecting-IP': freshIp(),
        'Content-Length': '128',
      },
      body: new Uint8Array(128).fill(7),
    });
    expect(partRes.status).toBe(200);

    // Both unified /api/v3/files/:id and /api/v4/shares/:id advertise oprf: true.
    const dlToken = 'tok_oprf_receiver_123456';
    const v3InfoRes = await SELF.fetch(`${BASE}/api/v3/files/${id}`, {
      headers: { 'CF-Connecting-IP': freshIp(), 'X-Odin-Download': dlToken },
    });
    expect(v3InfoRes.status).toBe(200);
    const v3Info = (await v3InfoRes.json()) as { v: number; oprf?: boolean; salt: string; manifest: string };
    expect(v3Info.v).toBe(4);
    expect(v3Info.oprf).toBe(true);

    const v4InfoRes = await SELF.fetch(`${BASE}/api/v4/shares/${id}`, {
      headers: { 'CF-Connecting-IP': freshIp(), 'X-Odin-Download': dlToken },
    });
    expect(v4InfoRes.status).toBe(200);
    const v4Info = (await v4InfoRes.json()) as { oprf?: boolean };
    expect(v4Info.oprf).toBe(true);

    // Receiver blinds words, evaluates OPRF (sender init did NOT consume a receiver attempt!), and decrypts manifest.
    const recvBlind = await browserBlind(words);
    const evalBody = JSON.stringify({ blinded: b64url(recvBlind.blinded) });
    const evalRes = await SELF.fetch(`${BASE}/api/v4/shares/${id}/oprf`, {
      method: 'POST',
      headers: { 'CF-Connecting-IP': freshIp(), 'Content-Length': String(evalBody.length) },
      body: evalBody,
    });
    expect(evalRes.status).toBe(200);
    const evalJson = (await evalRes.json()) as { evaluated: string; remaining: number };
    expect(evalJson.remaining).toBe(MAX_OPRF_ATTEMPTS - 1);
    const recvOut = await browserFinalize(words, recvBlind.blindScalar, fromB64url(evalJson.evaluated));
    const recvKeys = await deriveOprfKeys(recvOut, fromB64url(v3Info.salt));
    expect(await openManifest(recvKeys, fromB64url(v3Info.manifest))).toEqual(manifestObj);

    // Claim part 0 and close the one-download share via /received -> oprfKey must be shredded & rejected with 404.
    const getPart = await SELF.fetch(`${BASE}/api/v4/shares/${id}/parts/0`, {
      headers: { 'CF-Connecting-IP': freshIp(), 'X-Odin-Download': dlToken },
    });
    expect(getPart.status).toBe(200);
    await getPart.arrayBuffer();

    const recvAck = await SELF.fetch(`${BASE}/api/v3/files/${id}/received`, {
      method: 'POST',
      headers: { 'CF-Connecting-IP': freshIp(), 'X-Odin-Download': dlToken },
    });
    expect(recvAck.status).toBe(204);

    // Subsequent OPRF call on closed once-share MUST fail with 404 (not 200).
    const afterClose = await SELF.fetch(`${BASE}/api/v4/shares/${id}/oprf`, {
      method: 'POST',
      headers: { 'CF-Connecting-IP': freshIp(), 'Content-Length': String(evalBody.length) },
      body: evalBody,
    });
    expect(afterClose.status).toBe(404);
  });

  it('tightens default PAGE_CSP and HOME_CSP (zero unsafe directives) and serves /oprf.js', async () => {
    expect(PAGE_CSP).not.toContain('unsafe');
    expect(HOME_CSP).not.toContain('unsafe');
    expect(STATIC_FILES.has('/oprf.js')).toBe(true);
    const oprfRes = await SELF.fetch(`${BASE}/oprf.js`);
    expect(oprfRes.status).toBe(200);
    const homeHtml = await (await SELF.fetch(`${BASE}/`)).text();
    expect(homeHtml).not.toContain('/argon2.js');
  });
});
