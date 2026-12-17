import { describe, it, expect } from 'vitest';
import { createExecutionContext, env, SELF } from 'cloudflare:test';
import worker from '../index';
import { PAGE_CSP, parseFingerprints } from '../handlers/web';
import { ctLen, decryptStream, deriveKeys, parseShareCode } from '../../public/odin-v3.js';
import {
  BLOB_MAX,
  buildReport,
  expiresIn,
  formatBytes,
  fromB64url,
  httpError,
  safeName,
  sanitizeDisplayText,
  savePath,
  validateFileMeta,
} from '../../public/receive.js';

const run = (req: Request, e: typeof env) => worker.fetch(req, e, createExecutionContext());
const BASE = 'https://odin.test';
const DEFAULT_CSP = "default-src 'none'; frame-ancestors 'none'";
const FP1 = 'AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99:AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99';
const FP2 = '11:22:33:44:55:66:77:88:99:00:AA:BB:CC:DD:EE:FF:11:22:33:44:55:66:77:88:99:00:AA:BB:CC:DD:EE:FF';

function expectBaselineHeaders(res: Response, csp = DEFAULT_CSP) {
  expect(res.headers.get('Content-Security-Policy')).toBe(csp);
  expect(res.headers.get('Referrer-Policy')).toBe('no-referrer');
  expect(res.headers.get('X-Content-Type-Options')).toBe('nosniff');
}

describe('GET /privacy', () => {
  it('serves the privacy policy with the page headers and CSP-clean markup', async () => {
    const res = await SELF.fetch(`${BASE}/privacy`);
    expect(res.status).toBe(200);
    expect(res.headers.get('Content-Type')).toMatch(/^text\/html/);
    expectBaselineHeaders(res, PAGE_CSP);
    expect(res.headers.get('X-Frame-Options')).toBe('DENY');
    expect(res.headers.get('Cross-Origin-Opener-Policy')).toBe('same-origin');
    expect(res.headers.get('Cache-Control')).toBe('no-store');
    expect(res.headers.get('ETag')).toBeNull();
    const html = await res.text();
    expect(html).toContain('<h1>Privacy policy</h1>');
    expect(html).not.toContain('<script');
    expect(html).not.toContain('<style');
    expect(html).not.toMatch(/\sstyle\s*=/i);
    expect(html).not.toMatch(/\son[a-z]+\s*=/i);
    expect(html).toContain('two days');
  });

  it('supports HEAD /privacy with the page headers and no body', async () => {
    const res = await SELF.fetch(`${BASE}/privacy`, { method: 'HEAD' });
    expect(res.status).toBe(200);
    expect(res.headers.get('Content-Type')).toMatch(/^text\/html/);
    expectBaselineHeaders(res, PAGE_CSP);
    expect(res.headers.get('X-Frame-Options')).toBe('DENY');
    expect(res.headers.get('Cross-Origin-Opener-Policy')).toBe('same-origin');
    expect(res.headers.get('Cache-Control')).toBe('no-store');
    expect(res.headers.get('ETag')).toBeNull();
    expect(await res.text()).toBe('');
  });

  it('does not serve the raw privacy.html file', async () => {
    const res = await SELF.fetch(`${BASE}/privacy.html`);
    expect(res.status).toBe(404);
    expectBaselineHeaders(res);
    await res.arrayBuffer();
  });

  it('returns 500 with a generic error when /privacy assets are unavailable', async () => {
    const missing = await run(new Request(`${BASE}/privacy`), {
      ...env,
      ASSETS: undefined as unknown as Fetcher,
    });
    expect(missing.status).toBe(500);
    expectBaselineHeaders(missing);
    expect(await missing.json()).toEqual({ error: 'page unavailable' });
  });
});

describe('GET /d/:id', () => {
  it('serves the receive page with strict headers', async () => {
    const res = await SELF.fetch(`${BASE}/d/K7QM3XPA`);
    expect(res.status).toBe(200);
    expect(res.headers.get('Content-Type')).toMatch(/^text\/html/);
    expectBaselineHeaders(res, PAGE_CSP);
    expect(PAGE_CSP).toContain('img-src data:');
    expect(PAGE_CSP).not.toContain("img-src 'self'");
    // Only Argon2's WebAssembly may compile; no unsafe-eval or unsafe-inline.
    expect(PAGE_CSP.replace("'wasm-unsafe-eval'", '')).not.toContain('unsafe');
    expect(res.headers.get('X-Frame-Options')).toBe('DENY');
    expect(res.headers.get('Cross-Origin-Opener-Policy')).toBe('same-origin');
    expect(res.headers.get('Cache-Control')).toBe('no-store');
    expect(res.headers.get('ETag')).toBeNull();
    const html = await res.text();
    expect(html).toContain('<h1>Receive files</h1>');
    expect(html).toContain('src="/receive.js"');
    expect(html).toMatch(/<main>[\s\S]*<noscript>[\s\S]*<\/noscript>[\s\S]*<\/main>/);
    expect(html).not.toMatch(/https?:\/\/(?!www\.w3\.org)/); // no third-party scripts, fonts or analytics
  });

  it('has a report form that needs no inline script or style, with the key switch on', async () => {
    const html = await (await SELF.fetch(`${BASE}/d/K7QM3XPA`)).text();
    expect(html).toContain('id="report-form"');
    expect(html).toMatch(/<input id="report-key" type="checkbox" checked>/);
    for (const r of ['illegal', 'csam', 'malware', 'copyright', 'harassment', 'other']) {
      expect(html).toContain(`<option value="${r}">`);
    }
    expect(html).not.toMatch(/\son[a-z]+\s*=/i);
    expect(html).not.toMatch(/\sstyle\s*=/i);
    expect(html).not.toContain('<style');
    expect(html).not.toMatch(/<script(?![^>]*\ssrc=)/);
    expect(PAGE_CSP).toContain("connect-src 'self'");
  });

  it('ignores Range, If-None-Match and If-Modified-Since on /d/:id', async () => {
    const raw = await env.ASSETS.fetch(new Request(`${BASE}/receive`));
    const etag = raw.headers.get('ETag') ?? '"test-etag"';
    await raw.arrayBuffer();

    for (const headers of [
      { Range: 'bytes=0-15' },
      { 'If-None-Match': etag },
      { 'If-None-Match': '*' },
      { 'If-Modified-Since': 'Wed, 21 Oct 2099 07:28:00 GMT' },
      { Range: 'bytes=0-15', 'If-None-Match': etag },
    ] as Record<string, string>[]) {
      const res = await SELF.fetch(`${BASE}/d/K7QM3XPA`, { headers });
      expect(res.status).toBe(200);
      expectBaselineHeaders(res, PAGE_CSP);
      expect(res.headers.get('X-Frame-Options')).toBe('DENY');
      expect(res.headers.get('Cross-Origin-Opener-Policy')).toBe('same-origin');
      expect(res.headers.get('Cache-Control')).toBe('no-store');
      expect(res.headers.get('ETag')).toBeNull();
      expect(await res.text()).toContain('<h1>Receive files</h1>');
    }
  });

  it('serves /d/ for words codes, whose secret is all in the fragment', async () => {
    const res = await SELF.fetch(`${BASE}/d/`);
    expect(res.status).toBe(200);
    expect(res.headers.get('Content-Security-Policy')).toContain("'wasm-unsafe-eval'");
    expect(await res.text()).toContain('/argon2.js');
  });

  it('returns 404 with security headers and no-store for anything that is not an 8-symbol id', async () => {
    for (const p of ['/d', '/d/K7QM3XP', '/d/K7QM3XPAA', '/d/K7QM3XPA/', '/d/K7QM-XPA', '/receive', '/receive.html', '/nope']) {
      const res = await SELF.fetch(`${BASE}${p}`);
      expect(res.status, p).toBe(404);
      expectBaselineHeaders(res);
      expect(res.headers.get('Cache-Control')).toBe('no-store');
      await res.arrayBuffer();
    }
  });

  it('returns 500 with security headers when ASSETS is missing or returns non-200', async () => {
    const missing = await run(new Request(`${BASE}/d/K7QM3XPA`), {
      ...env,
      ASSETS: undefined as unknown as Fetcher,
    });
    expect(missing.status).toBe(500);
    expectBaselineHeaders(missing);
    expect(missing.headers.get('Cache-Control')).toBe('no-store');
    const missingText = await missing.text();
    expect(missingText).not.toContain('wrangler.toml.example');
    expect(JSON.parse(missingText)).toEqual({ error: 'receive page unavailable' });

    const missingStatic = await run(new Request(`${BASE}/receive.js`), {
      ...env,
      ASSETS: undefined as unknown as Fetcher,
    });
    expect(missingStatic.status).toBe(500);
    expectBaselineHeaders(missingStatic);
    expect(missingStatic.headers.get('Cache-Control')).toBe('no-store');
    const staticText = await missingStatic.text();
    expect(staticText).not.toContain('wrangler.toml.example');
    expect(JSON.parse(staticText)).toEqual({ error: 'asset unavailable' });

    const non200 = await run(new Request(`${BASE}/d/K7QM3XPA`), {
      ...env,
      ASSETS: {
        fetch: async () => new Response('<html>partial</html>', { status: 206 }),
      } as unknown as Fetcher,
    });
    expect(non200.status).toBe(500);
    expectBaselineHeaders(non200);
    expect(non200.headers.get('Cache-Control')).toBe('no-store');
    expect(await non200.json()).toEqual({ error: 'receive page unavailable' });
  });
});

describe('static files and baseline headers', () => {
  for (const path of ['/receive.js', '/odin-v3.js']) {
    it(`${path} is JavaScript with security headers and no-cache`, async () => {
      const res = await SELF.fetch(`${BASE}${path}`);
      expect(res.status).toBe(200);
      expect(res.headers.get('Content-Type')).toMatch(/^(text|application)\/javascript/);
      expectBaselineHeaders(res);
      expect(res.headers.get('Cache-Control')).toBe('no-cache');
      await res.arrayBuffer();
    });
  }

  it('ignores Range on static files', async () => {
    const res = await SELF.fetch(`${BASE}/receive.js`, { headers: { Range: 'bytes=0-15' } });
    expect(res.status).toBe(200);
    expectBaselineHeaders(res);
    expect(res.headers.get('Cache-Control')).toBe('no-cache');
    await res.arrayBuffer();
  });

  it('serves the stylesheet as CSS with security headers and accessibility rules', async () => {
    const res = await SELF.fetch(`${BASE}/receive.css`);
    expect(res.status).toBe(200);
    expect(res.headers.get('Content-Type')).toMatch(/^text\/css/);
    expectBaselineHeaders(res);
    expect(res.headers.get('Cache-Control')).toBe('no-cache');
    const css = await res.text();
    expect(css).toContain('border: 1px solid #6b6b6b;');
    expect(css).toMatch(/@media\s*\(prefers-reduced-motion:\s*reduce\)\s*\{[\s\S]*progress::-webkit-progress-value[\s\S]*\}/);
    expect(css).toContain('.doc p:not(.brand)');
    expect(css).not.toMatch(/\.doc p\s*,/);
  });

  it('sets baseline security headers on /api/v3/config', async () => {
    const res = await SELF.fetch(`${BASE}/api/v3/config`);
    expect(res.status).toBe(200);
    expectBaselineHeaders(res);
    await res.json();
  });
});

describe('GET /.well-known/apple-app-site-association', () => {
  it('lets the iOS app open /d/ links', async () => {
    const res = await SELF.fetch(`${BASE}/.well-known/apple-app-site-association`);
    expect(res.status).toBe(200);
    expect(res.headers.get('Content-Type')).toMatch(/^application\/json/);
    expect(await res.json()).toEqual({
      applinks: { details: [{ appIDs: ['X2955Z4CKQ.com.hash.odin'], components: [{ '/': '/d/*' }, { '/': '/D/*' }] }] },
    });
  });
});

describe('GET /.well-known/assetlinks.json', () => {
  it('lists every configured fingerprint for com.odin.odin', async () => {
    const res = await SELF.fetch(`${BASE}/.well-known/assetlinks.json`);
    expect(res.status).toBe(200);
    expect(res.headers.get('Content-Type')).toMatch(/^application\/json/);
    expectBaselineHeaders(res);
    expect(res.headers.get('Cache-Control')).toBe('public, max-age=300');
    expect(await res.json()).toEqual([
      {
        relation: ['delegate_permission/common.handle_all_urls'],
        target: {
          namespace: 'android_app',
          package_name: 'com.odin.odin',
          sha256_cert_fingerprints: [FP1, FP2],
        },
      },
    ]);
  });

  it('normalizes, deduplicates and drops invalid fingerprints', () => {
    const raw1 = FP1.replace(/:/g, '').toLowerCase();
    const raw2 = FP2.replace(/:/g, '');
    expect(
      parseFingerprints(
        `  sha256: ${FP1.toLowerCase()} , invalid, AA:BB:CC, SHA256:${raw2}, ${raw1}, ${FP2.toLowerCase()}, ${'GG'.repeat(32)} `,
      ),
    ).toEqual([FP1, FP2]);
    expect(parseFingerprints(undefined)).toEqual([]);
    expect(parseFingerprints(`AA:BB:CC, ${'A'.repeat(63)}, ${'A'.repeat(65)}`)).toEqual([]);
  });

  it('is 404 when ANDROID_CERT_SHA256 has no valid fingerprints', async () => {
    for (const value of [undefined, '', ' , ', 'AA:BB:CC, not-a-fingerprint']) {
      const res = await run(new Request(`${BASE}/.well-known/assetlinks.json`), {
        ...env,
        ANDROID_CERT_SHA256: value,
      });
      expect(res.status).toBe(404);
      expectBaselineHeaders(res);
      expect(res.headers.get('Cache-Control')).toBe('no-store');
      await res.arrayBuffer();
    }
  });
});

describe('receive.js helpers', () => {
  it('buildReport trims, caps, drops empties and sends the link only when asked', () => {
    const base = { id: 'K7QM3XPA', reason: 'malware', link: 'https://x/d/K7QM3XPA#KEY' };
    expect(buildReport({ ...base, details: '  ', contact: '', includeKey: false })).toEqual({ id: 'K7QM3XPA', reason: 'malware' });
    expect(buildReport({ ...base, link: '   \t\n ', details: 'bad', contact: '', includeKey: true })).toEqual({
      id: 'K7QM3XPA',
      reason: 'malware',
      details: 'bad',
    });
    expect(buildReport({ ...base, link: `  ${base.link}  `, details: ' bad ', contact: ' a@b.c ', includeKey: false })).toEqual({
      id: 'K7QM3XPA',
      reason: 'malware',
      details: 'bad',
      contact: 'a@b.c',
    });
    expect(buildReport({ ...base, link: `  ${base.link}  `, details: ' bad ', contact: ' a@b.c ', includeKey: true })).toEqual({
      ...base,
      details: 'bad',
      contact: 'a@b.c',
    });
    const long: Record<string, string> = buildReport({ ...base, details: 'x'.repeat(2000), contact: 'y'.repeat(500), link: 'z'.repeat(400), includeKey: true });
    expect(long.details).toHaveLength(1000);
    expect(long.contact).toHaveLength(200);
    expect(long.link).toHaveLength(300);
  });

  it('formats bytes like the app', () => {
    expect(formatBytes(0)).toBe('0 B');
    expect(formatBytes(0.5)).toBe('0.5 B');
    expect(formatBytes(Infinity)).toBe('0 B');
    expect(formatBytes(NaN)).toBe('0 B');
    expect(formatBytes(-10)).toBe('0 B');
    expect(formatBytes(512)).toBe('512 B');
    expect(formatBytes(1536)).toBe('1.5 KB');
    expect(formatBytes(100 * 1024 ** 2)).toBe('100.0 MB');
    expect(formatBytes(5 * 1024 ** 3)).toBe('5.0 GB');
  });

  it('sanitizes names to a basename', () => {
    expect(safeName('photo.jpg')).toBe('photo.jpg');
    expect(safeName('folder/photo.jpg/')).toBe('photo.jpg');
    expect(safeName('../../etc/passwd')).toBe('passwd');
    expect(safeName('C:\\Users\\me\\a.txt')).toBe('a.txt');
    expect(safeName('evil\u202Egpj.exe')).toBe('evilgpj.exe');
    expect(safeName('a\u061cb\u0085c\u009fd\u2028e\u2029.txt')).toBe('abcde.txt');
    expect(safeName('a<b>:c"d|e?f*.txt')).toBe('a_b__c_d_e_f_.txt');
    expect(safeName(' ..hidden. ')).toBe('hidden');
    expect(safeName('')).toBe('odin-download');
    expect(safeName(undefined)).toBe('odin-download');
    expect(safeName('/')).toBe('odin-download');
    expect(safeName('x'.repeat(300) + '.mp4')).toHaveLength(200);
    expect(safeName('x'.repeat(300) + '.mp4').endsWith('.mp4')).toBe(true);
    expect(safeName('a'.repeat(50) + '...' + 'b'.repeat(197))).toBe('b'.repeat(197));
    expect(safeName('a'.repeat(50) + '.'.repeat(199) + 'x')).toBe('x');
    expect(safeName('CON')).toBe('_CON');
    expect(safeName('CON.txt')).toBe('_CON.txt');
    expect(safeName('CON .txt')).toBe('_CON .txt');
    expect(safeName('nul.zip')).toBe('_nul.zip');
    expect(safeName('nul.zip', true)).toBe('_nul.zip');
    expect(safeName('com1')).toBe('_com1');
    expect(safeName('LPT9.log')).toBe('_LPT9.log');
    expect(safeName('COM¹')).toBe('_COM¹');
    expect(safeName('LPT²')).toBe('_LPT²');
    expect(safeName('CONIN$')).toBe('_CONIN$');
    expect(safeName('CONOUT$.txt')).toBe('_CONOUT$.txt');

    const truncReserved = safeName('a'.repeat(50) + '.CON.' + 'b'.repeat(195));
    expect(truncReserved).toBe('_CON.' + 'b'.repeat(195));
    expect(new TextEncoder().encode(truncReserved).length).toBeLessThanOrEqual(200);

    const exactReserved = safeName('a'.repeat(50) + 'CON.' + 'b'.repeat(196));
    expect(exactReserved.startsWith('_')).toBe(true);
    expect(new TextEncoder().encode(exactReserved).length).toBeLessThanOrEqual(200);

    const emoji = safeName('🎉'.repeat(100) + '.mp4');
    expect(new TextEncoder().encode(emoji).length).toBeLessThanOrEqual(200);
    expect(emoji.endsWith('.mp4')).toBe(true);
    expect(emoji).not.toMatch(/[\uD800-\uDBFF](?![\uDC00-\uDFFF])|(?<![\uD800-\uDBFF])[\uDC00-\uDFFF]/);
  });

  it('sanitizes display text', () => {
    expect(sanitizeDisplayText('dir/evil\u202Egpj.exe\u0000\u001f\u007f\u0085\u061c\u200e\u2066')).toBe('dir/evilgpj.exe');
    expect(sanitizeDisplayText(null)).toBe('');
    expect(sanitizeDisplayText(undefined)).toBe('');
  });

  it('saves zipped shares as .zip within the UTF-8 byte budget', () => {
    expect(safeName('files.zip', true)).toBe('files.zip');
    expect(safeName('Holiday', true)).toBe('Holiday.zip');
    const zippedLong = safeName('x'.repeat(300) + '.txt', true);
    expect(new TextEncoder().encode(zippedLong).length).toBeLessThanOrEqual(200);
    expect(zippedLong.endsWith('.zip')).toBe(true);
    const zippedEmoji = safeName('🎉'.repeat(100), true);
    expect(new TextEncoder().encode(zippedEmoji).length).toBeLessThanOrEqual(200);
    expect(zippedEmoji.endsWith('.zip')).toBe(true);
  });

  it('validates file metadata and ciphertext size against the manifest', () => {
    expect(() => validateFileMeta({ v: 3, ctSize: 16 }, { size: 0 })).not.toThrow();
    expect(() => validateFileMeta({ v: 3, ctSize: ctLen(1024) }, { size: 1024 })).not.toThrow();
    expect(() => validateFileMeta({ v: 2, ctSize: 16 }, { size: 0 })).toThrow(/metadata/i);
    expect(() => validateFileMeta(null, { size: 0 })).toThrow(/metadata/i);
    expect(() => validateFileMeta({ v: 3, ctSize: 16 }, null)).toThrow(/manifest/i);
    for (const [ctSize, size] of [
      [17, 0],
      [15, 0],
      [16, 1],
      [-1, 0],
      [16, -1],
      [NaN, 0],
      [16, NaN],
      [null, 0],
      [16, null],
      [16.5, 0],
      [16, 0.5],
      [Number.MAX_SAFE_INTEGER + 1, 0],
      [16, Number.MAX_SAFE_INTEGER + 1],
    ]) {
      expect(() => validateFileMeta({ v: 3, ctSize }, { size })).toThrow(/Ciphertext size/);
    }
  });

  it('chooses the save path and validates sizes', () => {
    expect(savePath(5 * 1024 ** 3, true)).toBe('picker');
    expect(savePath(5 * 1024 ** 3, true, ctLen(5 * 1024 ** 3))).toBe('picker');
    expect(savePath(BLOB_MAX, false)).toBe('blob');
    expect(savePath(BLOB_MAX, false, ctLen(BLOB_MAX))).toBe('blob');
    expect(savePath(BLOB_MAX + 1, false)).toBe('too-big');
    expect(savePath(BLOB_MAX + 1, false, ctLen(BLOB_MAX + 1))).toBe('too-big');

    expect(() => savePath(100, true, 100)).toThrow(/Ciphertext size/);
    expect(() => savePath(BLOB_MAX, false, ctLen(BLOB_MAX) + 1)).toThrow(/Ciphertext size/);
    for (const bad of [-1, NaN, null, 1.5, Number.MAX_SAFE_INTEGER + 1]) {
      expect(() => savePath(bad as unknown as number, false)).toThrow(/Ciphertext size/);
      expect(() => savePath(0, false, bad as unknown as number)).toThrow(/Ciphertext size/);
    }
  });

  it('describes the expiry', () => {
    const now = Date.parse('2026-12-15T00:00:00Z');
    expect(expiresIn('2026-12-15T00:10:00Z', now)).toBe('Expires in 10 minutes');
    expect(expiresIn('2026-12-15T23:00:00Z', now)).toBe('Expires in 23 hours');
    expect(expiresIn('2026-12-22T00:00:00Z', now)).toBe('Expires in 7 days');
    expect(expiresIn('2026-12-14T00:00:00Z', now)).toBe('Expires soon');
    expect(expiresIn('garbage', now)).toBe('Expires soon');
  });

  it('maps API errors to the page copy', () => {
    expect(httpError(200)).toBeNull();
    expect(httpError(404)).toBe('This file has expired or the link is wrong.');
    expect(httpError(429)).toBe('Too many tries, wait a minute.');
    expect(httpError(500)).toMatch(/Try again/);
  });

  it('decodes base64url and rejects invalid inputs', () => {
    expect([...fromB64url('AQID_-8')]).toEqual([1, 2, 3, 255, 239]);
    for (const bad of [null, undefined, 123, {}, 'not!valid', 'A']) {
      expect(() => fromB64url(bad)).toThrow(Error);
    }
  });
});

describe('odin-v3.js safe integer bounds', () => {
  it('rejects non-safe integers in ctLen and decryptStream', async () => {
    const unsafe = Number.MAX_SAFE_INTEGER + 1;
    expect(() => ctLen(unsafe)).toThrow(RangeError);
    expect(() => ctLen(Number.MAX_SAFE_INTEGER)).toThrow(RangeError);

    const keys = await deriveKeys('0'.repeat(20), new Uint8Array(16));
    expect(() => decryptStream(keys, { ctSize: 16, plainSize: unsafe })).toThrow(/Ciphertext size/);
    expect(() => decryptStream(keys, { ctSize: unsafe, plainSize: 0 })).toThrow(/Ciphertext size/);
    expect(() => decryptStream(keys, { ctSize: unsafe, plainSize: unsafe })).toThrow(/Ciphertext size/);
    expect(() => decryptStream(keys, { ctSize: 16, plainSize: 0, startChunk: unsafe })).toThrow(RangeError);
  });
});

describe('sanitizeDisplayText (swarm hardening)', () => {
  it('strips invisible and zero-width characters a sender could use to disguise a name', () => {
    for (const c of [
      '\u200b',
      '\u200c',
      '\u200d',
      '\u2060',
      '\ufeff',
      '\u00ad',
      '\u180e',
      '\u034f',
      '\u115f',
      '\u1160',
      '\u17b4',
      '\u17b5',
      '\u206a',
      '\u206f',
      '\u3164',
      '\uffa0',
      '\u{e0000}',
      '\u{e0041}',
      '\u{e007f}',
    ]) {
      expect(sanitizeDisplayText(`in${c}voice.pdf`), JSON.stringify(c)).toBe('invoice.pdf');
      expect(safeName(`in${c}voice.pdf`), JSON.stringify(c)).toBe('invoice.pdf');
    }
    expect(safeName('\u3164')).toBe('odin-download');
    expect(sanitizeDisplayText('a\u2764\ufe0fb')).toBe('a\u2764\ufe0fb');
    expect(safeName('a\u2764\ufe0fb.txt')).toBe('a\u2764\ufe0fb.txt');
  });

  it('parseShareCode accepts uppercase /D/ share links identically to lowercase /d/', () => {
    const id = 'K7QM3XPA';
    const secret = '7XK2QF9MPR4TW8ZDH3NV';
    expect(parseShareCode(`HTTPS://ODIN.PRISMWALLS.COM/D/${id}#${secret}`)).toEqual(
      parseShareCode(`https://odin.prismwalls.com/d/${id}#${secret}`),
    );
  });
});
