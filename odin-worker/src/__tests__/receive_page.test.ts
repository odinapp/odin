import { describe, it, expect } from 'vitest';
import { env, SELF } from 'cloudflare:test';
import worker from '../index';
import { PAGE_CSP } from '../handlers/web';
import { BLOB_MAX, expiresIn, formatBytes, fromB64url, httpError, safeName, savePath } from '../../public/receive.js';

const BASE = 'https://odin.test';

describe('GET /d/:id', () => {
  it('serves the receive page with strict headers', async () => {
    const res = await SELF.fetch(`${BASE}/d/K7QM3XPA`);
    expect(res.status).toBe(200);
    expect(res.headers.get('Content-Type')).toMatch(/^text\/html/);
    expect(res.headers.get('Content-Security-Policy')).toBe(PAGE_CSP);
    expect(PAGE_CSP).not.toContain('unsafe');
    expect(res.headers.get('Referrer-Policy')).toBe('no-referrer');
    expect(res.headers.get('X-Content-Type-Options')).toBe('nosniff');
    expect(res.headers.get('Cache-Control')).toBe('no-store');
    const html = await res.text();
    expect(html).toContain('<h1>Receive files</h1>');
    expect(html).toContain('src="/receive.js"');
    expect(html).not.toMatch(/https?:\/\/(?!www\.w3\.org)/); // no third-party scripts, fonts or analytics
  });

  it('returns 404 for anything that is not an 8-symbol id', async () => {
    for (const p of ['/d/', '/d/K7QM3XP', '/d/K7QM3XPAA', '/d/K7QM3XPA/', '/d/K7QM-XPA', '/receive', '/receive.html']) {
      expect((await SELF.fetch(`${BASE}${p}`)).status, p).toBe(404);
    }
  });
});

describe('static files', () => {
  for (const path of ['/receive.js', '/odin-v3.js']) {
    it(`${path} is JavaScript with nosniff`, async () => {
      const res = await SELF.fetch(`${BASE}${path}`);
      expect(res.status).toBe(200);
      expect(res.headers.get('Content-Type')).toMatch(/^(text|application)\/javascript/);
      expect(res.headers.get('X-Content-Type-Options')).toBe('nosniff');
      await res.arrayBuffer();
    });
  }

  it('serves the stylesheet as CSS', async () => {
    const res = await SELF.fetch(`${BASE}/receive.css`);
    expect(res.headers.get('Content-Type')).toMatch(/^text\/css/);
    await res.arrayBuffer();
  });
});

describe('GET /.well-known/assetlinks.json', () => {
  it('lists every configured fingerprint for com.odin.odin', async () => {
    const res = await SELF.fetch(`${BASE}/.well-known/assetlinks.json`);
    expect(res.status).toBe(200);
    expect(res.headers.get('Content-Type')).toMatch(/^application\/json/);
    expect(await res.json()).toEqual([
      {
        relation: ['delegate_permission/common.handle_all_urls'],
        target: {
          namespace: 'android_app',
          package_name: 'com.odin.odin',
          sha256_cert_fingerprints: ['AA:BB:CC', 'DD:EE:FF'],
        },
      },
    ]);
  });

  it('is 404 when ANDROID_CERT_SHA256 is unset or empty', async () => {
    for (const value of [undefined, '', ' , ']) {
      const res = await worker.fetch(new Request(`${BASE}/.well-known/assetlinks.json`), {
        ...env,
        ANDROID_CERT_SHA256: value,
      });
      expect(res.status).toBe(404);
    }
  });
});

describe('receive.js helpers', () => {
  it('formats bytes like the app', () => {
    expect(formatBytes(0)).toBe('0 B');
    expect(formatBytes(512)).toBe('512 B');
    expect(formatBytes(1536)).toBe('1.5 KB');
    expect(formatBytes(100 * 1024 ** 2)).toBe('100.0 MB');
    expect(formatBytes(5 * 1024 ** 3)).toBe('5.0 GB');
  });

  it('sanitizes names to a basename', () => {
    expect(safeName('photo.jpg')).toBe('photo.jpg');
    expect(safeName('../../etc/passwd')).toBe('passwd');
    expect(safeName('C:\\Users\\me\\a.txt')).toBe('a.txt');
    expect(safeName('evil\u202Egpj.exe')).toBe('evilgpj.exe');
    expect(safeName('a<b>:c"d|e?f*.txt')).toBe('a_b__c_d_e_f_.txt');
    expect(safeName(' ..hidden. ')).toBe('hidden');
    expect(safeName('')).toBe('odin-download');
    expect(safeName(undefined)).toBe('odin-download');
    expect(safeName('/')).toBe('odin-download');
    expect(safeName('x'.repeat(300) + '.mp4')).toHaveLength(200);
    expect(safeName('x'.repeat(300) + '.mp4').endsWith('.mp4')).toBe(true);
  });

  it('saves zipped shares as .zip', () => {
    expect(safeName('files.zip', true)).toBe('files.zip');
    expect(safeName('Holiday', true)).toBe('Holiday.zip');
  });

  it('chooses the save path', () => {
    expect(savePath(5 * 1024 ** 3, true)).toBe('picker');
    expect(savePath(BLOB_MAX, false)).toBe('blob');
    expect(savePath(BLOB_MAX + 1, false)).toBe('too-big');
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

  it('decodes base64url', () => {
    expect([...fromB64url('AQID_-8')]).toEqual([1, 2, 3, 255, 239]);
  });
});
