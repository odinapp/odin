import { describe, it, expect, vi } from 'vitest';
import { createExecutionContext, env, SELF } from 'cloudflare:test';
import worker from '../index';
import { ARGON2_WORKER_CSP, HOME_CSP, PAGE_CSP, STATIC_FILES, WORKER_CSP, parseFingerprints } from '../handlers/web';
import { CHUNK_PT, PARALLEL_MIN_BYTES, ctLen, decryptStream, deriveKeys, fetchPayload, parseShareCode } from '../../public/odin-v3.js';
import { WORDS } from '../../public/words.js';
import { TEXT } from '../../public/receive-text.js';
import { zipFiles } from '../../public/send.js';
import {
  APP_STORE,
  BLOB_MAX,
  BLOB_MAX_IOS,
  LANGUAGES,
  MISSING_SECRET,
  OPFS_MARGIN,
  PLAY_STORE,
  appLinks,
  buildReport,
  downloadError,
  expiresIn,
  extractShareInput,
  fromB64url,
  httpError,
  isInAppBrowser,
  notFound,
  onlyMedia,
  pickLanguage,
  pipeDecrypted,
  platformOf,
  safeName,
  saveName,
  savePath,
  saveToBlob,
  senderDetails,
  setLanguage,
  t,
  translateProgress,
  userError,
  validateFileMeta,
  zipMedia,
} from '../../public/receive.js';
import { TransferRate, formatBytes, formatTimeLeft, progressText, sanitizeDisplayText } from '../../public/format.js';
import { hashRedirect, limitLabel, receivePath } from '../../public/home.js';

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

describe('GET / and /terms', () => {
  it('serves a front page with the store links, the code form and CSP-clean markup', async () => {
    const res = await SELF.fetch(`${BASE}/`);
    expect(res.status).toBe(200);
    expectBaselineHeaders(res, HOME_CSP);
    expect(HOME_CSP).toContain("img-src 'self' data:");
    const html = await res.text();
    expect(html).toContain(APP_STORE);
    expect(html).toContain(PLAY_STORE);
    expect(html).toContain('class="open-form"');
    expect(html).not.toMatch(/<style|\sstyle\s*=|\son[a-z]+\s*=/i);
    for (const [, path] of html.matchAll(/(?:src|href)="(\/[^"]+)"/g)) {
      const asset = await SELF.fetch(`${BASE}${path}`);
      expect(asset.status, path).toBe(200);
      await asset.arrayBuffer();
    }
  });

  it('has what the 3D box needs: a canvas, five steps, its bundle and the events from send.js', async () => {
    const html = await (await SELF.fetch(`${BASE}/`)).text();
    expect(html).toContain('<canvas id="stage" aria-hidden="true">');
    expect(html.match(/<section[^>]* data-scene/g)).toHaveLength(5);
    expect(await (await SELF.fetch(`${BASE}/home.js`)).text()).toContain("import('./scene.js')");
    const scene = await SELF.fetch(`${BASE}/scene.js`);
    expect(scene.status).toBe(200);
    const bundle = await scene.text();
    const sent = [...(await (await SELF.fetch(`${BASE}/send.js`)).text()).matchAll(/tell\('([a-z-]+)'/g)].map((m) => m[1]);
    expect(new Set(sent)).toEqual(new Set(['odin-files', 'odin-progress', 'odin-sent']));
    for (const event of sent) expect(bundle).toContain(event);
    for (const hook of ['webglcontextlost', 'webglcontextrestored', 'visibilitychange']) {
      expect(bundle, hook).toContain(hook);
    }
    expect(bundle).not.toMatch(/\beval\(|new Function\(/); // the page policy would block them
  });

  it('serves the fonts that receive.css names, and lets the pages load them', async () => {
    const css = await (await SELF.fetch(`${BASE}/receive.css`)).text();
    const fonts = [...css.matchAll(/url\('(\/[^']+\.woff2)'\)/g)].map((m) => m[1]);
    expect(fonts).toHaveLength(3);
    for (const path of fonts) {
      const res = await SELF.fetch(`${BASE}${path}`);
      expect(res.status, path).toBe(200);
      expect(res.headers.get('Content-Type')).toBe('font/woff2');
      await res.arrayBuffer();
    }
    for (const csp of [HOME_CSP, PAGE_CSP]) expect(csp).toContain("font-src 'self'");
  });

  it('serves the terms, and links them from the front page', async () => {
    const res = await SELF.fetch(`${BASE}/terms`);
    expect(res.status).toBe(200);
    expectBaselineHeaders(res, PAGE_CSP);
    expect(await res.text()).toContain('<h1>Terms of use</h1>');
  });

  it('sends pasted text to a /d/ path on this site, never anywhere else', () => {
    const words = '/d/#tiger-taco-squad-bunch-latch';
    expect(receivePath('tiger taco squad bunch latch')).toBe(words);
    expect(receivePath(' Tiger, Taco. squad-bunch latch ')).toBe(words);
    expect(receivePath(`Here: https://odin.prismwalls.com${words} bye`)).toBe(words);
    expect(receivePath('https://odin.prismwalls.com/d/%23tiger-taco-squad-bunch-latch')).toBe(words);
    expect(receivePath('https://evil.example/d/#tiger-taco-squad-bunch-latch')).toBe(words);
    expect(receivePath('96W1SERA-E13M-YPW2-PMYQ-JGCK-6M27')).toBe('/d/96W1SERA#E13MYPW2PMYQJGCK6M27');
    for (const empty of ['', '   ', '!!', null]) expect(receivePath(empty)).toBeNull();
    expect(parseShareCode(new URL(receivePath('tiger taco squad bunch latch')!, BASE).href).secret).toBeTruthy();
  });

  it('redirects front-page word hashes to /d/ while leaving #receive alone', () => {
    expect(hashRedirect('#tiger-taco-squad-bunch-latch')).toBe('/d/#tiger-taco-squad-bunch-latch');
    expect(hashRedirect('#7XK2QF9MPR4TW8ZDH3NV')).toBe('/d/#7XK2QF9MPR4TW8ZDH3NV');
    for (const stay of ['#receive', '#', '', null, undefined]) expect(hashRedirect(stay as string)).toBeNull();
  });

  it('labels the free limit and ignores nonsense', () => {
    expect([1024 ** 3, 1.5 * 1024 ** 3, 500 * 1024 ** 2].map(limitLabel)).toEqual(['1 GB', '1.5 GB', '500 MB']);
    for (const bad of [undefined, NaN, 0, -5, '1 GB']) expect(limitLabel(bad as number)).toBeNull();
  });
});

describe('HTML pages', () => {
  it('all tell Cloudflare not to add its analytics script, on GET and HEAD', async () => {
    for (const p of ['/', '/terms', '/privacy', '/d', '/d/', '/d/K7QM3XPA', '/nope']) {
      for (const method of ['GET', 'HEAD']) {
        const res = await SELF.fetch(`${BASE}${p}`, { method });
        expect(res.headers.get('Content-Type'), `${method} ${p}`).toMatch(/^text\/html/);
        expect(res.headers.get('Cache-Control'), `${method} ${p}`).toBe('no-store, no-transform');
        await res.arrayBuffer();
      }
    }
  });
});

describe('GET /privacy', () => {
  it('serves the privacy policy with the page headers and CSP-clean markup', async () => {
    const res = await SELF.fetch(`${BASE}/privacy`);
    expect(res.status).toBe(200);
    expect(res.headers.get('Content-Type')).toMatch(/^text\/html/);
    expectBaselineHeaders(res, PAGE_CSP);
    expect(res.headers.get('X-Frame-Options')).toBe('DENY');
    expect(res.headers.get('Cross-Origin-Opener-Policy')).toBe('same-origin');
    expect(res.headers.get('Cache-Control')).toBe('no-store, no-transform');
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
    expect(res.headers.get('Cache-Control')).toBe('no-store, no-transform');
    expect(res.headers.get('ETag')).toBeNull();
    expect(await res.text()).toBe('');
  });

  it('does not serve the raw privacy.html file', async () => {
    const res = await SELF.fetch(`${BASE}/privacy.html`);
    expect(res.status).toBe(404);
    expectBaselineHeaders(res, PAGE_CSP);
    expect(await res.text()).not.toContain('Privacy policy</h1>');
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
    // Zero unsafe directives on the main document: legacy Argon2 WASM runs strictly inside /argon2-worker.js.
    expect(PAGE_CSP).not.toContain('unsafe');
    expect(res.headers.get('X-Frame-Options')).toBe('DENY');
    expect(res.headers.get('Cross-Origin-Opener-Policy')).toBe('same-origin');
    expect(res.headers.get('Cache-Control')).toBe('no-store, no-transform');
    expect(res.headers.get('ETag')).toBeNull();
    const html = await res.text();
    expect(html).toContain('<h1>Receive files</h1>');
    expect(html).toContain('src="/receive.js"');
    expect(html).toMatch(/<main>[\s\S]*<noscript>[\s\S]*<\/noscript>[\s\S]*<\/main>/);
    expect(html).not.toMatch(/https?:\/\/(?!www\.w3\.org|odin\.prismwalls\.com\/og\.png)/); // no third-party scripts, fonts or analytics
  });

  it('has a report form that needs no inline script or style, with the key switch on', async () => {
    const html = await (await SELF.fetch(`${BASE}/d/K7QM3XPA`)).text();
    expect(html).toContain('id="report-form"');
    expect(html).toMatch(/<input id="report-key" type="checkbox" checked[ >]/);
    expect(html).toContain('Include the link');
    expect(html).toContain("Lets Odin open the file to check it. Without it we can't see what's inside.");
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
      expect(res.headers.get('Cache-Control')).toBe('no-store, no-transform');
      expect(res.headers.get('ETag')).toBeNull();
      expect(await res.text()).toContain('<h1>Receive files</h1>');
    }
  });

  it('serves /d/ without eager argon2.js or wasm-unsafe-eval on the main document', async () => {
    const res = await SELF.fetch(`${BASE}/d/`);
    expect(res.status).toBe(200);
    expect(res.headers.get('Content-Security-Policy')).not.toContain("'wasm-unsafe-eval'");
    expect(await res.text()).not.toContain('/argon2.js');
  });

  it('serves the code form page for /d', async () => {
    for (const p of ['/d', '/D', '/d/']) {
      const res = await SELF.fetch(`${BASE}${p}`);
      expect(res.status, p).toBe(200);
      expect(res.headers.get('Content-Type')).toMatch(/^text\/html/);
      expectBaselineHeaders(res, PAGE_CSP);
      expect(res.headers.get('Cache-Control')).toBe('no-store, no-transform');
      expect(await res.text()).toContain('Paste the link or type the 5 words');
    }
  });

  it('answers other page paths with the receive page and a 404 status', async () => {
    for (const p of ['/d/K7QM3XP', '/d/K7QM3XPAA', '/d/K7QM3XPA/', '/d/K7QM-XPA', '/d/K7QM3XPA%237XK2', '/receive', '/receive.html', '/nope']) {
      const res = await SELF.fetch(`${BASE}${p}`);
      expect(res.status, p).toBe(404);
      expect(res.headers.get('Content-Type'), p).toMatch(/^text\/html/);
      expectBaselineHeaders(res, PAGE_CSP);
      expect(res.headers.get('X-Frame-Options')).toBe('DENY');
      expect(res.headers.get('Cache-Control')).toBe('no-store, no-transform');
      expect(await res.text()).toContain('<h1>Receive files</h1>');
    }
    const head = await SELF.fetch(`${BASE}/nope`, { method: 'HEAD' });
    expect(head.status).toBe(404);
    expect(await head.text()).toBe('');
  });

  it('keeps JSON 404s for API and well-known paths and for other methods', async () => {
    for (const [p, method] of [
      ['/api/v3/nope', 'GET'],
      ['/.well-known/nope', 'GET'],
      ['/nope', 'POST'],
    ]) {
      const res = await SELF.fetch(`${BASE}${p}`, { method });
      expect(res.status, p).toBe(404);
      expectBaselineHeaders(res);
      expect(res.headers.get('Cache-Control')).toBe('no-store');
      expect(await res.json()).toEqual({ error: 'not found' });
    }
  });

  it('has page meta for link previews, never with a secret, and phone-friendly inputs', async () => {
    const html = await (await SELF.fetch(`${BASE}/d/`)).text();
    const desc = 'Odin sends big files privately. They are end-to-end encrypted, so only people with this link can open them.';
    expect(html).toContain('<meta name="theme-color" content="#050407">');
    expect(html).toContain(`<meta name="description" content="${desc}">`);
    expect(html).toContain('<meta property="og:title" content="Someone sent you files with Odin">');
    expect(html).toContain(`<meta property="og:description" content="${desc}">`);
    expect(html).toContain('<meta property="og:image" content="https://odin.prismwalls.com/og.png">');
    expect(html).toContain('<meta property="og:image:width" content="1200">');
    expect(html).toContain('<meta property="og:image:height" content="630">');
    expect(html).toContain('<meta property="og:image:alt"');
    expect(html).toContain('<meta name="twitter:card" content="summary_large_image">');
    expect(html).not.toContain('og:url');
    expect(html).toContain('<label for="code">Paste the link or type the 5 words</label>');
    expect(html).toMatch(/<button id="retry" type="button" class="primary" hidden>Try again<\/button>/);
    for (const id of ['open-app', 'get-app', 'copy-link', 'note', 'photos-zip', 'sender', 'sender-from', 'sender-note', 'sender-disclaimer', 'once-note']) {
      expect(html).toContain(`id="${id}"`);
    }
    expect(html).toMatch(/<div id="sender" class="sender" hidden>/);
    expect(html).toMatch(/<p id="once-note" class="muted" hidden>This link works for one download\. After that it stops\.<\/p>/);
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
  for (const path of ['/receive.js', '/receive-text.js', '/odin-v3.js', '/words.js', '/argon2.js']) {
    it(`${path} is JavaScript with security headers and no-cache`, async () => {
      const res = await SELF.fetch(`${BASE}${path}`);
      expect(res.status).toBe(200);
      expect(res.headers.get('Content-Type')).toMatch(/^(text|application)\/javascript/);
      expectBaselineHeaders(res);
      expect(res.headers.get('Cache-Control')).toBe('no-cache');
      await res.arrayBuffer();
    });
  }

  it('serves the argon2 worker with wasm-unsafe-eval CSP and no connect-src', async () => {
    expect(STATIC_FILES.has('/argon2-worker.js')).toBe(true);
    const res = await SELF.fetch(`${BASE}/argon2-worker.js`);
    expect(res.status).toBe(200);
    expect(res.headers.get('Content-Type')).toMatch(/^(text|application)\/javascript/);
    expect(res.headers.get('Content-Security-Policy')).toBe(ARGON2_WORKER_CSP);
    expect(ARGON2_WORKER_CSP).toContain("script-src 'self' 'wasm-unsafe-eval'");
    expect(ARGON2_WORKER_CSP.replace("'wasm-unsafe-eval'", '')).not.toContain('unsafe');
    expect(ARGON2_WORKER_CSP).not.toContain('connect-src');
    expect(res.headers.get('X-Content-Type-Options')).toBe('nosniff');
    expect(res.headers.get('Cache-Control')).toBe('no-cache');
    const js = await res.text();
    expect(js).toContain("importScripts('/argon2.js')");
  });

  it('wordsRoot runs in /argon2-worker.js and recovers cleanly on retry after a transient worker error', async () => {
    const g = globalThis as Record<string, unknown>;
    const realWorker = g.Worker;
    const spawned: string[] = [];
    const expectedWorkerRoot = new Uint8Array(32).fill(42);
    let failFirst = false;

    class FlakyWorker {
      onmessage: ((ev: { data: unknown }) => void) | null = null;
      onerror: ((ev: unknown) => void) | null = null;
      constructor(url: string) {
        spawned.push(url);
      }
      postMessage(msg: { id: number; words: string }) {
        if (failFirst) {
          failFirst = false;
          queueMicrotask(() => this.onerror?.({ preventDefault() {} }));
          return;
        }
        queueMicrotask(() => this.onmessage?.({ data: { id: msg.id, root: expectedWorkerRoot } }));
      }
      terminate() {}
    }

    try {
      const { wordsRoot } = await import('../../public/odin-v3.js');
      g.Worker = FlakyWorker;
      const r1 = await wordsRoot('worker-test-code-1');
      expect(r1).toEqual(expectedWorkerRoot);
      expect(spawned).toEqual(['/argon2-worker.js']);

      // Simulate a transient worker error: must reject cleanly without permanently latching broken.
      failFirst = true;
      await expect(wordsRoot('worker-test-code-2')).rejects.toThrow(/decrypter/i);

      // Retrying the same words spawns a fresh /argon2-worker.js and succeeds.
      const r2 = await wordsRoot('worker-test-code-2');
      expect(r2).toEqual(expectedWorkerRoot);
      expect(spawned).toEqual(['/argon2-worker.js', '/argon2-worker.js']);
    } finally {
      if (realWorker === undefined) delete g.Worker;
      else g.Worker = realWorker;
    }
  });

  it('serves the save worker with a CSP that lets it fetch the file and import the decrypter', async () => {
    expect(STATIC_FILES.has('/save-worker.js')).toBe(true);
    const res = await SELF.fetch(`${BASE}/save-worker.js`);
    expect(res.status).toBe(200);
    expect(res.headers.get('Content-Type')).toMatch(/^(text|application)\/javascript/);
    expect(res.headers.get('Content-Security-Policy')).toBe(WORKER_CSP);
    expect(WORKER_CSP).toContain("connect-src 'self'");
    expect(WORKER_CSP).toContain("script-src 'self'");
    expect(WORKER_CSP).not.toContain('unsafe');
    expect(res.headers.get('X-Content-Type-Options')).toBe('nosniff');
    expect(res.headers.get('Cache-Control')).toBe('no-cache');
    const js = await res.text();
    expect(js).toContain("from './odin-v3.js'");
    expect(js).toContain('createSyncAccessHandle');
  });

  it('save worker writes the decrypted bytes, and stops when the disk takes only part of a chunk', async () => {
    const plain = new TextEncoder().encode('hello odin');
    const keys = await deriveKeys('7XK2QF9MPR4TW8ZDH3NV', new Uint8Array(16));
    const iv = new Uint8Array(12);
    iv[11] = 1; // chunk 0, final
    const ct = new Uint8Array(await crypto.subtle.encrypt({ name: 'AES-GCM', iv }, keys.payload, plain));
    const g = globalThis as Record<string, unknown>;
    let short = false;
    let written = new Uint8Array(0);
    const posted: Record<string, unknown>[] = [];
    const access = {
      truncate: () => void (written = new Uint8Array(0)),
      write: (chunk: Uint8Array) => {
        const n = short ? chunk.byteLength - 1 : chunk.byteLength;
        written = Uint8Array.from([...written, ...chunk.subarray(0, n)]);
        return n;
      },
      flush: () => {},
      close: () => {},
    };
    Object.defineProperty(g.navigator as object, 'storage', {
      configurable: true,
      value: { getDirectory: async () => ({ getFileHandle: async () => ({ createSyncAccessHandle: async () => access }) }) },
    });
    const realFetch = g.fetch;
    g.onmessage = null;
    g.postMessage = (m: Record<string, unknown>) => posted.push(m);
    g.fetch = async () => new Response(ct);
    try {
      await import('../../public/save-worker.js');
      const run = (g.onmessage as unknown as (e: unknown) => Promise<void>).bind(g);
      const job = { id: 'K7QM3XPA', key: keys.payload, ctSize: ct.length, plainSize: plain.length, file: 'f' };
      await run({ data: job });
      expect(posted.at(-1)).toEqual({ saved: true });
      expect(written).toEqual(plain);
      short = true;
      posted.length = 0;
      await run({ data: job });
      expect(posted).toEqual([{ error: 'short write', name: 'QuotaExceededError' }]);
      expect(downloadError(posted[0])).toContain("isn't enough free space");

      short = false;
      const badTag = ct.slice();
      badTag[badTag.length - 1] ^= 1;
      for (const [label, body, pattern] of [
        ['bad auth tag', badTag, /authentication/],
        ['trailing byte', new Uint8Array([...ct, 0]), /Trailing/],
        ['truncated', ct.subarray(0, ct.length - 1), /truncated/],
      ] as const) {
        posted.length = 0;
        g.fetch = async () => new Response(body);
        await run({ data: job });
        expect(posted.some((m) => m.saved), label).toBe(false);
        const msg = posted.at(-1)!;
        expect(String(msg.error), label).toMatch(pattern);
        expect(downloadError(Object.assign(new Error(String(msg.error)), { name: String(msg.name) })), label).toMatch(
          /damaged or incomplete/,
        );
      }
    } finally {
      g.fetch = realFetch;
      delete g.postMessage;
      delete (g.navigator as Record<string, unknown>).storage;
    }
  });

  it('save worker and receive.js run 4-way parallel Range downloads for >= 16 MiB and fall back on HTTP 200', async () => {
    // Build a real 16-chunk (16 MiB, >= PARALLEL_MIN_BYTES) encrypted payload.
    const plain = new Uint8Array(16 * CHUNK_PT);
    for (let c = 0; c < 16; c++) {
      plain[c * CHUNK_PT] = c + 1;
      plain[(c + 1) * CHUNK_PT - 1] = (c * 13 + 7) & 0xff;
    }
    const keys = await deriveKeys('7XK2QF9MPR4TW8ZDH3NV', new Uint8Array(16).fill(3));
    const ctParts: Uint8Array[] = [];
    for (let c = 0; c < 16; c++) {
      const iv = new Uint8Array(12);
      new DataView(iv.buffer).setUint32(7, c);
      iv[11] = c === 15 ? 1 : 0;
      const piece = plain.subarray(c * CHUNK_PT, (c + 1) * CHUNK_PT);
      ctParts.push(new Uint8Array(await crypto.subtle.encrypt({ name: 'AES-GCM', iv }, keys.payload, piece)));
    }
    const ct = new Uint8Array(ctLen(plain.length));
    let off = 0;
    for (const p of ctParts) (ct.set(p, off), (off += p.length));
    expect(ct.length).toBe(PARALLEL_MIN_BYTES);

    const g = globalThis as Record<string, unknown>;
    const realFetch = g.fetch;
    const rangeHeaders: (string | null)[] = [];
    let force200 = false;
    let reverseDelay = false;

    const mockFetch = async (_input: unknown, init?: RequestInit) => {
      const range = new Headers(init?.headers).get('Range');
      rangeHeaders.push(range);
      if (force200 || !range) {
        return new Response(ct, { status: 200, headers: { 'Content-Length': String(ct.length) } });
      }
      const m = /^bytes=(\d+)-(\d+)$/.exec(range)!;
      const start = Number(m[1]);
      const end = Number(m[2]);
      const slice = ct.subarray(start, end + 1);
      if (reverseDelay && start === 0) {
        await new Promise((r) => setTimeout(r, 15));
      }
      return new Response(slice, {
        status: 206,
        headers: {
          'Content-Range': `bytes ${start}-${end}/${ct.length}`,
          'Content-Length': String(slice.length),
        },
      });
    };

    const shareObj = {
      id: 'K7QM3XPA',
      info: { ctSize: ct.length },
      keys,
      manifest: { size: plain.length },
    };

    try {
      g.fetch = mockFetch;

      // 1. save-worker.js OPFS parallel 4-way 206 writes at exact offsets
      const opfsBuf = new Uint8Array(plain.length);
      const posted: Record<string, unknown>[] = [];
      const access = {
        truncate: () => opfsBuf.fill(0),
        write: (chunk: Uint8Array, opts?: { at?: number }) => {
          opfsBuf.set(chunk, opts?.at ?? 0);
          return chunk.byteLength;
        },
        flush: () => {},
        close: () => {},
      };
      Object.defineProperty(g.navigator as object, 'storage', {
        configurable: true,
        value: { getDirectory: async () => ({ getFileHandle: async () => ({ createSyncAccessHandle: async () => access }) }) },
      });
      g.postMessage = (m: Record<string, unknown>) => posted.push(m);
      await import('../../public/save-worker.js');
      const runWorker = (g.onmessage as unknown as (e: unknown) => Promise<void>).bind(g);
      const job = { id: 'K7QM3XPA', key: keys.payload, ctSize: ct.length, plainSize: plain.length, file: 'big' };
      await runWorker({ data: job });
      expect(rangeHeaders).toHaveLength(4);
      expect(posted.at(-1)).toEqual({ saved: true });
      expect(posted.some((m) => m.done === plain.length)).toBe(true);
      expect(opfsBuf[0]).toBe(1);
      expect(opfsBuf[15 * CHUNK_PT]).toBe(16);
      expect(opfsBuf[plain.length - 1]).toBe(plain[plain.length - 1]);

      // 2. save-worker.js graceful fallback on HTTP 200
      rangeHeaders.length = 0;
      posted.length = 0;
      force200 = true;
      await runWorker({ data: job });
      expect(posted.at(-1)).toEqual({ saved: true });
      expect(opfsBuf[0]).toBe(1);
      expect(opfsBuf[15 * CHUNK_PT]).toBe(16);

      // 3. saveToBlob 4-way parallel 206
      force200 = false;
      rangeHeaders.length = 0;
      const blobProgress: number[] = [];
      const blob = await saveToBlob(shareObj, (n: number) => blobProgress.push(n), new AbortController().signal);
      expect(rangeHeaders).toHaveLength(4);
      expect(blob.size).toBe(plain.length);
      expect(blobProgress.at(-1)).toBe(plain.length);
      const blobBytes = new Uint8Array(await blob.arrayBuffer());
      expect(blobBytes[0]).toBe(1);
      expect(blobBytes[8 * CHUNK_PT]).toBe(9);
      expect(blobBytes[plain.length - 1]).toBe(plain[plain.length - 1]);

      // 4. pipeDecrypted into seekable FileSystemWritableFileStream-like sink (positioned writes)
      rangeHeaders.length = 0;
      const seekBuf = new Uint8Array(plain.length);
      let seekClosed = false;
      const seekSink = Object.assign(
        new WritableStream({
          write(entry: { type: string; position: number; data: Uint8Array }) {
            expect(entry.type).toBe('write');
            seekBuf.set(entry.data, entry.position);
          },
          close() {
            seekClosed = true;
          },
        }),
        { seek: async () => {} },
      );
      await pipeDecrypted(shareObj, () => {}, new AbortController().signal, seekSink);
      expect(rangeHeaders).toHaveLength(4);
      expect(seekClosed).toBe(true);
      expect(seekBuf[0]).toBe(1);
      expect(seekBuf[12 * CHUNK_PT]).toBe(13);
      expect(seekBuf[plain.length - 1]).toBe(plain[plain.length - 1]);

      // 5. pipeDecrypted into generic sequential WritableStream (even when range 0 is delayed!)
      rangeHeaders.length = 0;
      reverseDelay = true;
      const seqFirstBytes: number[] = [];
      const seqSink = new WritableStream<Uint8Array>({
        write(chunk) {
          seqFirstBytes.push(chunk[0]);
        },
      });
      await pipeDecrypted(shareObj, () => {}, new AbortController().signal, seqSink);
      expect(rangeHeaders).toHaveLength(4);
      expect(seqFirstBytes).toEqual([1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16]);

      // 6. pipeDecrypted graceful fallback when server returns 200 instead of 206
      reverseDelay = false;
      force200 = true;
      const fbFirstBytes: number[] = [];
      await pipeDecrypted(
        shareObj,
        () => {},
        new AbortController().signal,
        new WritableStream<Uint8Array>({ write: (c) => void fbFirstBytes.push(c[0]) }),
      );
      expect(fbFirstBytes).toEqual([1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16]);

      // 7. Parallel callers must stop and reject on an auth failure in one range (never save/close).
      force200 = false;
      const badCt = ct.slice();
      badCt[10 * CHUNK_PT + 10 * 16 + 100] ^= 1; // corrupt chunk 10 (range 2)
      const origCt = ct;
      g.fetch = async (_input: unknown, init?: RequestInit) => {
        const range = new Headers(init?.headers).get('Range')!;
        const m = /^bytes=(\d+)-(\d+)$/.exec(range)!;
        const start = Number(m[1]);
        const end = Number(m[2]);
        const slice = badCt.subarray(start, end + 1);
        return new Response(slice, {
          status: 206,
          headers: {
            'Content-Range': `bytes ${start}-${end}/${origCt.length}`,
            'Content-Length': String(slice.length),
          },
        });
      };

      // 7a. save-worker.js parallel path
      posted.length = 0;
      await runWorker({ data: job });
      expect(posted.some((m) => m.saved)).toBe(false);
      const parallelErr = posted.at(-1)!;
      expect(String(parallelErr.error)).toMatch(/authentication/);
      expect(
        downloadError(Object.assign(new Error(String(parallelErr.error)), { name: String(parallelErr.name) })),
      ).toMatch(/damaged or incomplete/);

      // 7b. saveToBlob parallel path
      await expect(saveToBlob(shareObj, () => {}, new AbortController().signal)).rejects.toThrow(/authentication/);

      // 7c. pipeDecrypted parallel seekable path
      let seekBadClosed = false;
      let seekBadAborted = false;
      const seekBadSink = Object.assign(
        new WritableStream({
          write() {},
          close() {
            seekBadClosed = true;
          },
          abort() {
            seekBadAborted = true;
          },
        }),
        { seek: async () => {} },
      );
      await expect(pipeDecrypted(shareObj, () => {}, new AbortController().signal, seekBadSink)).rejects.toThrow(
        /authentication/,
      );
      expect(seekBadClosed).toBe(false);
      expect(seekBadAborted).toBe(true);

      // 7d. pipeDecrypted parallel sequential path
      let seqBadClosed = false;
      let seqBadAborted = false;
      const seqBadSink = new WritableStream({
        write() {},
        close() {
          seqBadClosed = true;
        },
        abort() {
          seqBadAborted = true;
        },
      });
      await expect(pipeDecrypted(shareObj, () => {}, new AbortController().signal, seqBadSink)).rejects.toThrow(
        /authentication/,
      );
      expect(seqBadClosed).toBe(false);
      expect(seqBadAborted).toBe(true);
    } finally {
      g.fetch = realFetch;
      delete g.postMessage;
      delete g.onmessage;
      delete (g.navigator as Record<string, unknown>).storage;
    }
  }, 20_000);

  it('save worker and receive.js single-stream callers reject bad auth, trailing bytes and truncation', async () => {
    const plain = new TextEncoder().encode('hello odin');
    const keys = await deriveKeys('7XK2QF9MPR4TW8ZDH3NV', new Uint8Array(16).fill(5));
    const iv = new Uint8Array(12);
    iv[11] = 1;
    const ct = new Uint8Array(await crypto.subtle.encrypt({ name: 'AES-GCM', iv }, keys.payload, plain));
    const badTag = ct.slice();
    badTag[badTag.length - 1] ^= 1;
    const trailing = new Uint8Array([...ct, 0]);
    const truncated = ct.subarray(0, ct.length - 1);

    const g = globalThis as Record<string, unknown>;
    const realFetch = g.fetch;
    const shareObj = { id: 'K7QM3XPA', info: { ctSize: ct.length }, keys, manifest: { size: plain.length } };
    try {
      for (const [label, body, pattern] of [
        ['bad auth tag', badTag, /authentication/],
        ['trailing byte', trailing, /Trailing/],
        ['truncated', truncated, /truncated/],
      ] as const) {
        g.fetch = async () => new Response(body);
        await expect(saveToBlob(shareObj, () => {}, new AbortController().signal), `saveToBlob ${label}`).rejects.toThrow(
          pattern,
        );

        let closed = false;
        let aborted = false;
        const sink = new WritableStream({
          write() {},
          close() {
            closed = true;
          },
          abort() {
            aborted = true;
          },
        });
        await expect(
          pipeDecrypted(shareObj, () => {}, new AbortController().signal, sink),
          `pipeDecrypted ${label}`,
        ).rejects.toThrow(pattern);
        expect(closed, `pipeDecrypted ${label} closed`).toBe(false);
        expect(aborted, `pipeDecrypted ${label} aborted`).toBe(true);
      }
    } finally {
      g.fetch = realFetch;
    }
  });

  it('keeps only the last few words roots in memory', async () => {
    const g = globalThis as Record<string, unknown>;
    let calls = 0;
    g.hashwasm = { argon2id: async () => (calls++, new Uint8Array(32)) };
    try {
      const { wordsRoot } = await import('../../public/odin-v3.js');
      for (let i = 0; i < 17; i++) await wordsRoot(`w-${i}`);
      await wordsRoot('w-16'); // still cached
      expect(calls).toBe(17);
      await wordsRoot('w-0'); // the oldest was dropped
      expect(calls).toBe(18);
    } finally {
      delete g.hashwasm;
    }
  });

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
    expect(css).toContain('border: 1.5px solid #ffffff73;'); // at least 3:1 against the page and the card
    expect(css).toMatch(/@media\s*\(prefers-reduced-motion:\s*reduce\)\s*\{[\s\S]*progress::-webkit-progress-value[\s\S]*\}/);
    expect(css).toContain('.doc p:not(.brand)');
    expect(css).not.toMatch(/\.doc p\s*,/);
    expect(css).toContain('[hidden] { display: none !important; }');
    expect(css).not.toMatch(/font: 1[0-5]px/); // iOS zooms into inputs under 16px
    expect(css).toMatch(/button\.link \{ min-height: 44px;/);
    expect(css).toMatch(/\.button \{[^}]*border: 1\.5px solid #ffffff73;/);
    expect(css).toMatch(/#report-form \.check \{[^}]*min-height: 44px;/);
    expect(css).toMatch(/#report-form \.check input \{[^}]*min-height: 0;/);

    const homeCss = await (await SELF.fetch(`${BASE}/home.css`)).text();
    expect(homeCss).not.toMatch(/touch-action:\s*pan-y\s*;/); // pan-y alone blocks pinch-zoom
    expect(homeCss).toContain('touch-action: pan-y pinch-zoom;');
    expect(homeCss).toContain('.no-gl .home .intro { max-width: none; }');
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
    const big = 5 * 1024 ** 3;
    expect(savePath(big, { picker: true })).toBe('picker');
    expect(savePath(big, { picker: true, opfs: true }, ctLen(big))).toBe('picker');
    expect(savePath(BLOB_MAX, {})).toBe('blob');
    expect(savePath(BLOB_MAX, {}, ctLen(BLOB_MAX))).toBe('blob');
    expect(savePath(BLOB_MAX + 1, {})).toBe('too-big');
    expect(savePath(BLOB_MAX + 1, {}, ctLen(BLOB_MAX + 1))).toBe('too-big');
    // OPFS lifts the memory limit when there is room on disk.
    expect(savePath(big, { opfs: true })).toBe('opfs');
    expect(savePath(big, { opfs: true, free: big + OPFS_MARGIN })).toBe('opfs');
    expect(savePath(big, { opfs: true, free: big })).toBe('no-space');
    expect(savePath(1024, { opfs: true, free: 0 })).toBe('blob');
    // iPhone gets a smaller in-memory limit.
    expect(savePath(BLOB_MAX_IOS, { blobMax: BLOB_MAX_IOS })).toBe('blob');
    expect(savePath(BLOB_MAX_IOS + 1, { blobMax: BLOB_MAX_IOS })).toBe('too-big');

    expect(() => savePath(100, { picker: true }, 100)).toThrow(/Ciphertext size/);
    expect(() => savePath(BLOB_MAX, {}, ctLen(BLOB_MAX) + 1)).toThrow(/Ciphertext size/);
    for (const bad of [-1, NaN, null, 1.5, Number.MAX_SAFE_INTEGER + 1]) {
      expect(() => savePath(bad as unknown as number, {})).toThrow(/Ciphertext size/);
      expect(() => savePath(0, {}, bad as unknown as number)).toThrow(/Ciphertext size/);
    }
  });

  it('finds the link or code in pasted text', () => {
    const words = WORDS.slice(0, 5);
    const link = `https://odin.prismwalls.com/d/#${words.join('-')}`;
    expect(extractShareInput(`Hey, here's the file ${link} thanks!\nSee you`)).toBe(link);
    expect(parseShareCode(extractShareInput(`${link}\nSent with Odin`))).toEqual({ id: null, secret: words.join('-') });
    // %23 is an encoded #.
    const v3 = parseShareCode(extractShareInput('https://odin.prismwalls.com/d/K7QM3XPA%237XK2QF9MPR4TW8ZDH3NV'));
    expect(v3).toEqual({ id: 'K7QM3XPA', secret: '7XK2QF9MPR4TW8ZDH3NV' });
    expect(parseShareCode(extractShareInput('code: K7QM3XPA-7XK2-QF9M-PR4T-W8ZD-H3NV thx'))).toEqual(v3);
    // Five code words inside a sentence.
    expect(extractShareInput(`The code is ${words.join(' ')}. Enjoy!`)).toBe(words.join(' '));
    expect(extractShareInput(`  ${words.join(' ')}  `)).toBe(words.join(' '));
    // Nothing to find: left as is, so the parser can explain.
    expect(extractShareInput('hello there')).toBe('hello there');
  });

  it('detects the platform and in-app browsers', () => {
    const iphone =
      'Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1';
    const android = 'Mozilla/5.0 (Linux; Android 15; Pixel 9) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0 Mobile Safari/537.36';
    const mac = 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15';
    expect(platformOf(iphone)).toBe('ios');
    expect(platformOf(mac, 5)).toBe('ios'); // iPad
    expect(platformOf(mac, 0)).toBe('desktop');
    expect(platformOf(android)).toBe('android');
    expect(isInAppBrowser(iphone)).toBe(false);
    expect(isInAppBrowser(android)).toBe(false);
    for (const tag of ['Instagram 300.0', '[FBAN/FBIOS;FBAV/450.0]', 'WhatsApp/2.24', 'GSA/300.0', 'Telegram-iOS', 'LinkedInApp']) {
      expect(isInAppBrowser(`${iphone} ${tag}`), tag).toBe(true);
    }
    expect(isInAppBrowser(android.replace('Pixel 9)', 'Pixel 9; wv)'))).toBe(true);
  });

  it('builds the app and store links per platform', () => {
    const link = 'https://odin.prismwalls.com/d/#acid-acorn-acre-acts-afar';
    // Safari reloads the page instead of opening the app, so it gets no button.
    const safari = 'Mozilla/5.0 (iPhone; CPU iPhone OS 27_0 like Mac OS X) Version/27.0 Mobile/15E148 Safari/604.1';
    expect(appLinks(link, 'ios', safari)).toEqual({ open: null, store: APP_STORE });
    for (const tag of ['CriOS/140.0', 'WhatsApp/2.24']) {
      expect(appLinks(link, 'ios', `${safari} ${tag}`), tag).toEqual({ open: link, store: APP_STORE });
    }
    expect(APP_STORE).toBe('https://apps.apple.com/app/id6761715226');
    expect(PLAY_STORE).toBe('https://play.google.com/store/apps/details?id=com.odin.odin');
    const android = appLinks(link, 'android');
    expect(android.store).toBe(PLAY_STORE);
    expect(android.open).toBe(
      'intent://odin.prismwalls.com/d/#acid-acorn-acre-acts-afar#Intent;scheme=https;package=com.odin.odin;' +
        `S.browser_fallback_url=${encodeURIComponent(PLAY_STORE)};end`,
    );
    expect(appLinks(link, 'desktop')).toEqual({ open: null, store: null });
  });

  it('ports TransferRate: smoothed speed, time left and stalls', () => {
    let now = 0;
    const rate = new TransferRate(5000, () => now);
    const MB = 1024 * 1024;
    expect(rate.describe(100 * MB)).toBeNull();
    rate.add(0);
    now = 100;
    rate.add(MB); // too close to measure
    expect(rate.bytesPerSecond).toBeNull();
    now = 1000;
    rate.add(10 * MB);
    expect(rate.bytesPerSecond).toBe(10 * MB);
    expect(rate.describe(100 * MB)).toBe('10.0 MB/s · about 10 s left');
    now = 2000;
    rate.add(30 * MB); // a 20 MB/s second moves the average a fifth of the way
    expect(rate.bytesPerSecond).toBeCloseTo(12 * MB);
    expect(progressText(30 * MB, 100 * MB, rate)).toBe('30.0 MB of 100.0 MB · 12.0 MB/s · about 5 s left');
    now = 13000;
    expect(rate.describe(100 * MB)).toBe('Waiting for the network…');
    rate.add(0); // restart from zero
    expect(rate.bytesPerSecond).toBeNull();
    expect(progressText(0, 100 * MB, rate)).toBe('0 B of 100.0 MB');
  });

  it('formats time left like the app', () => {
    expect(formatTimeLeft(3000)).toBe('almost done');
    expect(formatTimeLeft(41000)).toBe('about 45 s left');
    expect(formatTimeLeft(150000)).toBe('about 3 min left');
    expect(formatTimeLeft(3600000)).toBe('about 1 h left');
    expect(formatTimeLeft(4800000)).toBe('about 1 h 20 min left');
    expect(formatTimeLeft(7170000)).toBe('about 2 h left');
  });

  it('turns download failures into plain words', () => {
    expect(downloadError(new TypeError('Load failed'))).toMatch(/^The connection dropped/);
    expect(downloadError(Object.assign(new Error('x'), { name: 'NetworkError' }))).toMatch(/^The connection dropped/);
    expect(downloadError(new Error('Chunk 3 failed authentication.'))).toMatch(/damaged or incomplete/);
    expect(downloadError(new Error('The download is truncated.'))).toMatch(/damaged or incomplete/);
    expect(downloadError(Object.assign(new Error('quota'), { name: 'QuotaExceededError' }))).toMatch(/free space/);
    expect(downloadError(userError('Too many tries, wait a minute.'))).toBe('Too many tries, wait a minute.');
    expect(downloadError(new Error('The operation failed for an operation-specific reason'))).toBe(
      'Something went wrong. Tap Download to try again.',
    );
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
    expect(httpError(404)).toMatch(/^This link has ended/);
    expect(httpError(404, 'used')).toBe(
      'This link was for one download, and it has been used. Ask the sender to send the files again.',
    );
    expect(httpError(429)).toBe('Too many tries, wait a minute.');
    expect(httpError(429, 'in_use')).toBe(
      'Someone is already downloading these files. This link works for one download. If they stop, you can try again in about 2 minutes.',
    );
    expect(httpError(500)).toMatch(/Try again/);
  });

  it('cleans and caps senderDetails from the manifest', () => {
    expect(senderDetails(null)).toEqual({ from: null, note: null });
    expect(senderDetails({})).toEqual({ from: null, note: null });
    expect(senderDetails({ from: '  \u200b\u202e ', note: ' \n\t\u061c  ' })).toEqual({ from: null, note: null });
    expect(senderDetails({ from: 42, note: ['hi'] })).toEqual({ from: null, note: null });
    expect(senderDetails({ from: '  Sam\u202e\u0007\nX  ', note: 'line 1  \r\nline 2\u202e\u0000  \nline 3  ' })).toEqual({
      from: 'SamX',
      note: 'line 1\nline 2\nline 3',
    });
    const overFrom = senderDetails({ from: '🎉'.repeat(120), note: 'a'.repeat(1200) });
    expect(Array.from(overFrom.from!)).toHaveLength(100);
    expect(Array.from(overFrom.note!)).toHaveLength(1000);
  });

  it('sends X-Odin-Download on all range requests only for one-download links, and surfaces used/in_use errors', async () => {
    const plain = new Uint8Array(16 * CHUNK_PT);
    const keys = await deriveKeys('7XK2QF9MPR4TW8ZDH3NV', new Uint8Array(16).fill(9));
    const ctParts: Uint8Array[] = [];
    for (let c = 0; c < 16; c++) {
      const iv = new Uint8Array(12);
      new DataView(iv.buffer).setUint32(7, c);
      iv[11] = c === 15 ? 1 : 0;
      ctParts.push(new Uint8Array(await crypto.subtle.encrypt({ name: 'AES-GCM', iv }, keys.payload, plain.subarray(c * CHUNK_PT, (c + 1) * CHUNK_PT))));
    }
    const ct = new Uint8Array(ctLen(plain.length));
    let off = 0;
    for (const p of ctParts) (ct.set(p, off), (off += p.length));

    const g = globalThis as Record<string, unknown>;
    const realFetch = g.fetch;
    const seenTokens: (string | null)[] = [];
    const rangeMock = async (_input: unknown, init?: RequestInit) => {
      const headers = new Headers(init?.headers);
      seenTokens.push(headers.get('X-Odin-Download'));
      const m = /^bytes=(\d+)-(\d+)$/.exec(headers.get('Range')!)!;
      const start = Number(m[1]);
      const end = Number(m[2]);
      return new Response(ct.subarray(start, end + 1), {
        status: 206,
        headers: { 'Content-Range': `bytes ${start}-${end}/${ct.length}`, 'Content-Length': String(end - start + 1) },
      });
    };
    const token = 'a'.repeat(43);
    const normalShare = { id: 'K7QM3XPA', info: { ctSize: ct.length }, keys, manifest: { size: plain.length } };
    const onceShare = { ...normalShare, token };
    try {
      g.fetch = rangeMock;
      await saveToBlob(onceShare, () => {}, new AbortController().signal);
      expect(seenTokens).toEqual([token, token, token, token]);

      seenTokens.length = 0;
      await pipeDecrypted(onceShare, () => {}, new AbortController().signal, new WritableStream({ write() {} }));
      expect(seenTokens).toEqual([token, token, token, token]);

      seenTokens.length = 0;
      await saveToBlob(normalShare, () => {}, new AbortController().signal);
      expect(seenTokens).toEqual([null, null, null, null]);

      // save-worker.js forwards token on every range request and passes JSON error code on failure.
      const posted: Record<string, unknown>[] = [];
      const access = { truncate: () => {}, write: (c: Uint8Array) => c.byteLength, flush: () => {}, close: () => {} };
      Object.defineProperty(g.navigator as object, 'storage', {
        configurable: true,
        value: { getDirectory: async () => ({ getFileHandle: async () => ({ createSyncAccessHandle: async () => access }) }) },
      });
      g.onmessage = null;
      g.postMessage = (m: Record<string, unknown>) => posted.push(m);
      vi.resetModules();
      await import('../../public/save-worker.js');
      const runWorker = (g.onmessage as unknown as (e: unknown) => Promise<void>).bind(g);

      seenTokens.length = 0;
      await runWorker({ data: { id: 'K7QM3XPA', key: keys.payload, ctSize: ct.length, plainSize: plain.length, file: 't', token } });
      expect(seenTokens).toEqual([token, token, token, token]);
      expect(posted.at(-1)).toEqual({ saved: true });

      g.fetch = async () => new Response(JSON.stringify({ error: 'used' }), { status: 404, headers: { 'Content-Type': 'application/json' } });
      posted.length = 0;
      await runWorker({ data: { id: 'K7QM3XPA', key: keys.payload, ctSize: ct.length, plainSize: plain.length, file: 't', token } });
      expect(posted.at(-1)).toMatchObject({ error: 'http', status: 404, code: 'used' });
      expect(await saveToBlob(onceShare, () => {}, new AbortController().signal).catch(downloadError)).toBe(
        'This link was for one download, and it has been used. Ask the sender to send the files again.',
      );

      g.fetch = async () => new Response(JSON.stringify({ error: 'in_use' }), { status: 429, headers: { 'Content-Type': 'application/json' } });
      posted.length = 0;
      await runWorker({ data: { id: 'K7QM3XPA', key: keys.payload, ctSize: ct.length, plainSize: plain.length, file: 't', token } });
      expect(posted.at(-1)).toMatchObject({ error: 'http', status: 429, code: 'in_use' });
      expect(await pipeDecrypted(onceShare, () => {}, new AbortController().signal, new WritableStream({ write() {} })).catch(downloadError)).toBe(
        'Someone is already downloading these files. This link works for one download. If they stop, you can try again in about 2 minutes.',
      );
    } finally {
      g.fetch = realFetch;
      delete g.postMessage;
      delete g.onmessage;
      delete (g.navigator as Record<string, unknown>).storage;
    }
  }, 20_000);

  it('decodes base64url and rejects invalid inputs', () => {
    expect([...fromB64url('AQID_-8')]).toEqual([1, 2, 3, 255, 239]);
    for (const bad of [null, undefined, 123, {}, 'not!valid', 'A']) {
      expect(() => fromB64url(bad)).toThrow(Error);
    }
  });
});

describe('a download over a bad connection', () => {
  const CT = Uint8Array.from({ length: 5000 }, (_, i) => i % 251);
  const noWait = async () => {};
  const read = async (body: ReadableStream<Uint8Array>) => new Uint8Array(await new Response(body).arrayBuffer());

  /** Serves CT, ranges included. `drops`: how many bytes each answer gives before the connection dies (null: all). */
  function server(drops: (number | null)[], status?: () => number) {
    const ranges: (string | null)[] = [];
    const fetch = async (_url: unknown, init?: RequestInit) => {
      const range = new Headers(init?.headers).get('Range');
      ranges.push(range);
      const code = status?.() ?? 200;
      if (code !== 200) return new Response(null, { status: code, headers: { 'Retry-After': '7' } });
      const [from, to] = range ? range.slice(6).split('-').map(Number) : [0, CT.length - 1];
      const keep = drops.length ? drops.shift()! : null;
      const bytes = CT.slice(from, to + 1);
      let sent = false;
      const body = new ReadableStream<Uint8Array>({
        pull(c) {
          if (!sent && keep !== 0) c.enqueue(keep === null ? bytes : bytes.slice(0, keep));
          else if (keep === null) c.close();
          else c.error(new TypeError('network error'));
          sent = true;
        },
      });
      return new Response(body, {
        status: range ? 206 : 200,
        headers: range ? { 'Content-Range': `bytes ${from}-${to}/${CT.length}` } : {},
      });
    };
    return { ranges, fetch };
  }

  async function withFetch<T>(fetch: unknown, run: () => Promise<T>): Promise<T> {
    const g = globalThis as Record<string, unknown>;
    const real = g.fetch;
    g.fetch = fetch;
    try {
      return await run();
    } finally {
      g.fetch = real;
    }
  }

  it('asks only for the missing bytes after each drop', async () => {
    const s = server([1000, 0, 500]);
    const got = await withFetch(s.fetch, async () => read((await fetchPayload('K7QM3XPA', CT.length, { sleep: noWait })).body));
    expect(got).toEqual(CT);
    expect(s.ranges).toEqual([null, 'bytes=1000-4999', 'bytes=1000-4999', 'bytes=1500-4999']);
  });

  it('stays inside its own range', async () => {
    const s = server([100]);
    const range = { byteStart: 2000, byteEnd: 2999 };
    const got = await withFetch(s.fetch, async () =>
      read((await fetchPayload('K7QM3XPA', CT.length, { range, sleep: noWait })).body),
    );
    expect(got).toEqual(CT.slice(2000, 3000));
    expect(s.ranges).toEqual(['bytes=2000-2999', 'bytes=2100-2999']);
  });

  it('gives up with a connection error when nothing more arrives', async () => {
    const s = server([1000, ...Array(50).fill(0)]);
    const failed = await withFetch(s.fetch, async () =>
      read((await fetchPayload('K7QM3XPA', CT.length, { sleep: noWait })).body).catch((e) => e),
    );
    expect(downloadError(failed)).toMatch(/^The connection dropped/);
    expect(s.ranges.length).toBeLessThan(12);
  });

  it('stays the same downloader of a one-download link after a drop, and never waits for someone else to finish', async () => {
    const tokens: (string | null)[] = [];
    const s = server([1000]);
    const token = 'a'.repeat(64);
    const got = await withFetch(
      (url: unknown, init?: RequestInit) => {
        tokens.push(new Headers(init?.headers).get('X-Odin-Download'));
        return s.fetch(url, init);
      },
      async () => read((await fetchPayload('K7QM3XPA', CT.length, { token, sleep: noWait })).body),
    );
    expect(got).toEqual(CT);
    expect(tokens).toEqual([token, token]);

    const waits: number[] = [];
    const busy = await withFetch(
      async () => new Response('{"error":"in_use"}', { status: 429, headers: { 'Retry-After': '30' } }),
      () => fetchPayload('K7QM3XPA', CT.length, { token, sleep: async (ms) => void waits.push(ms) }).catch((e) => e),
    );
    expect(waits).toEqual([]);
    expect(downloadError(busy)).toMatch(/^Someone is already downloading/);
  });

  it('waits as long as a busy server asks, and stops at once when the file is gone', async () => {
    const waits: number[] = [];
    let code = 429;
    const s = server([], () => code);
    const got = await withFetch(s.fetch, async () =>
      read((await fetchPayload('K7QM3XPA', CT.length, { sleep: async (ms) => (waits.push(ms), void (code = 200)) })).body),
    );
    expect(got).toEqual(CT);
    expect(waits).toEqual([7000]);

    s.ranges.length = 0;
    code = 404;
    const gone = await withFetch(s.fetch, () => fetchPayload('K7QM3XPA', CT.length, { sleep: noWait }).catch((e) => e));
    expect(downloadError(gone)).toBe(httpError(404));
    expect(s.ranges).toHaveLength(1);
  });

  it('stops when the person cancels while it waits', async () => {
    const ctrl = new AbortController();
    const s = server([1000]);
    const failed = await withFetch(s.fetch, async () =>
      read(
        (await fetchPayload('K7QM3XPA', CT.length, { signal: ctrl.signal, sleep: async () => ctrl.abort() })).body,
      ).catch((e) => e),
    );
    expect(failed.name).toBe('AbortError');
    expect(s.ranges).toHaveLength(1);
  });

  it('wakes immediately when the body is cancelled during a long retry wait', async () => {
    let calls = 0;
    const mockFetch = async () => {
      calls++;
      if (calls === 1) {
        let sent = false;
        return new Response(
          new ReadableStream<Uint8Array>({
            pull(c) {
              if (!sent) c.enqueue(CT.slice(0, 500));
              else c.error(new TypeError('network error'));
              sent = true;
            },
          }),
          { status: 200 },
        );
      }
      return new Response(null, { status: 429, headers: { 'Retry-After': '60' } });
    };
    const started = Date.now();
    await withFetch(mockFetch, async () => {
      const res = await fetchPayload('K7QM3XPA', CT.length);
      const reader = res.body.getReader();
      expect((await reader.read()).value).toEqual(CT.slice(0, 500));
      const pendingRead = reader.read().catch(() => null);
      await new Promise((r) => setTimeout(r, 20));
      await reader.cancel();
      await pendingRead;
    });
    expect(Date.now() - started).toBeLessThan(1500);
  });

  it('stops a tiny-progress drop loop instead of retrying endlessly', async () => {
    const s = server(Array(50).fill(100));
    const failed = await withFetch(s.fetch, async () =>
      read((await fetchPayload('K7QM3XPA', CT.length, { sleep: noWait })).body).catch((e) => e),
    );
    expect(failed.name).toBe('NetworkError');
    expect(s.ranges.length).toBeLessThan(12);
  });

  it('caps 429 retries and rejects unreasonable Retry-After waits', async () => {
    const waits: number[] = [];
    const huge = async () => new Response(null, { status: 429, headers: { 'Retry-After': '3600' } });
    const errHuge = await withFetch(huge, () =>
      fetchPayload('K7QM3XPA', CT.length, { sleep: async (ms) => void waits.push(ms) }).catch((e) => e),
    );
    expect(errHuge.status).toBe(429);
    expect(waits).toEqual([]);

    let calls = 0;
    const always429 = async () => (calls++, new Response(null, { status: 429, headers: { 'Retry-After': '5' } }));
    const errCap = await withFetch(always429, () =>
      fetchPayload('K7QM3XPA', CT.length, { sleep: async (ms) => void waits.push(ms) }).catch((e) => e),
    );
    expect(errCap.status).toBe(429);
    expect(calls).toBe(3); // initial + 2 retries
    expect(waits).toEqual([5000, 5000]);
  });

  it('handles 404 and 5xx in the middle of a resumed download', async () => {
    let midCode = 404;
    let reqs = 0;
    const s = server([1000], () => (++reqs === 1 ? 200 : midCode));
    const gone = await withFetch(s.fetch, async () =>
      read((await fetchPayload('K7QM3XPA', CT.length, { sleep: noWait })).body).catch((e) => e),
    );
    expect(gone.status).toBe(404);
    expect(downloadError(gone)).toBe(httpError(404));
    expect(reqs).toBe(2);

    midCode = 503;
    reqs = 0;
    const s5 = server([1000], () => (++reqs === 1 ? 200 : reqs === 2 ? midCode : 200));
    const recovered = await withFetch(s5.fetch, async () =>
      read((await fetchPayload('K7QM3XPA', CT.length, { sleep: noWait })).body),
    );
    expect(recovered).toEqual(CT);
  });

  it('errors instead of truncating when a server ignores Range on mid-stream resume, and recovers at byte 0', async () => {
    let calls = 0;
    const ignoreRangeMid = async () => {
      calls++;
      if (calls === 1) {
        let sent = false;
        return new Response(
          new ReadableStream<Uint8Array>({
            pull(c) {
              if (!sent) c.enqueue(CT.slice(0, 1000));
              else c.error(new TypeError('drop'));
              sent = true;
            },
          }),
          { status: 200 },
        );
      }
      // Server ignores Range and sends 200 from byte 0.
      return new Response(CT, { status: 200 });
    };
    const err = await withFetch(ignoreRangeMid, async () =>
      read((await fetchPayload('K7QM3XPA', CT.length, { sleep: noWait })).body).catch((e) => e),
    );
    expect(err.name).toBe('NetworkError');

    // Drop before any byte arrived: retries without Range and accepts 200.
    calls = 0;
    const ranges: (string | null)[] = [];
    const ignoreRangeAtZero = async (_url: unknown, init?: RequestInit) => {
      ranges.push(new Headers(init?.headers).get('Range'));
      calls++;
      if (calls === 1) {
        return new Response(
          new ReadableStream<Uint8Array>({
            pull(c) {
              c.error(new TypeError('drop'));
            },
          }),
          { status: 200 },
        );
      }
      return new Response(CT, { status: 200 });
    };
    const got = await withFetch(ignoreRangeAtZero, async () =>
      read((await fetchPayload('K7QM3XPA', CT.length, { sleep: noWait })).body),
    );
    expect(got).toEqual(CT);
    expect(ranges).toEqual([null, null]);
  });

  it('recovers from a stalled stream after stallMs without unhandled rejections', async () => {
    let calls = 0;
    const mockFetch = async (_url: unknown, init?: RequestInit) => {
      calls++;
      if (calls === 1) {
        let sent = false;
        return new Response(
          new ReadableStream<Uint8Array>({
            pull(c) {
              if (!sent) {
                sent = true;
                c.enqueue(CT.slice(0, 1200));
                return;
              }
              return new Promise(() => {}); // Stalls forever unless aborted.
            },
          }),
          { status: 200 },
        );
      }
      const range = new Headers(init?.headers).get('Range')!;
      const [from, to] = range.slice(6).split('-').map(Number);
      return new Response(CT.slice(from, to + 1), {
        status: 206,
        headers: { 'Content-Range': `bytes ${from}-${to}/${CT.length}` },
      });
    };
    const got = await withFetch(mockFetch, async () =>
      read((await fetchPayload('K7QM3XPA', CT.length, { sleep: noWait, stallMs: 25 })).body),
    );
    expect(got).toEqual(CT);
    expect(calls).toBe(2);
  });

  it('bounds offline retries instead of looping forever, and recovers when back online', async () => {
    const nav = (globalThis as Record<string, unknown>).navigator as Record<string, unknown>;
    const origDesc = Object.getOwnPropertyDescriptor(nav, 'onLine');
    const setOnline = (v: boolean) => Object.defineProperty(nav, 'onLine', { configurable: true, get: () => v });
    try {
      setOnline(false);
      let calls = 0;
      const alwaysDown = async () => (calls++, Promise.reject(new TypeError('offline')));
      const err = await withFetch(alwaysDown, () =>
        fetchPayload('K7QM3XPA', CT.length, { sleep: noWait }).catch((e) => e),
      );
      expect(err.name).toBe('NetworkError');
      expect(calls).toBe(20);

      // Coming back online after 10 offline failures still has a full online retry budget.
      calls = 0;
      const flaky = async () => {
        calls++;
        if (calls <= 10) throw new TypeError('offline');
        if (calls === 11) setOnline(true);
        if (calls <= 14) throw new TypeError('transient');
        return new Response(CT, { status: 200 });
      };
      const got = await withFetch(flaky, async () =>
        read((await fetchPayload('K7QM3XPA', CT.length, { sleep: noWait })).body),
      );
      expect(got).toEqual(CT);
    } finally {
      if (origDesc) Object.defineProperty(nav, 'onLine', origDesc);
      else delete nav.onLine;
    }
  });

  it('cancels already-open sibling range bodies when one parallel range fails with 404', async () => {
    const plain = new Uint8Array(16 * CHUNK_PT);
    const keys = await deriveKeys('7XK2QF9MPR4TW8ZDH3NV', new Uint8Array(16).fill(9));
    const ctSize = ctLen(plain.length);
    const cancelledRanges: string[] = [];
    let idx = 0;
    const mockFetch = async (_url: unknown, init?: RequestInit) => {
      const range = new Headers(init?.headers).get('Range')!;
      const n = idx++;
      if (n === 3) return new Response(null, { status: 404 });
      const [from, to] = range.slice(6).split('-').map(Number);
      const body = new ReadableStream<Uint8Array>({
        cancel() {
          cancelledRanges.push(range);
        },
      });
      return new Response(body, {
        status: 206,
        headers: { 'Content-Range': `bytes ${from}-${to}/${ctSize}` },
      });
    };
    const shareObj = { id: 'K7QM3XPA', info: { ctSize }, keys, manifest: { size: plain.length } };
    const err = await withFetch(mockFetch, () =>
      saveToBlob(shareObj, () => {}, new AbortController().signal).catch((e) => e),
    );
    expect(err.status).toBe(404);
    expect(cancelledRanges).toHaveLength(3);
  });

  it('rejects reading a mismatched 206 Content-Range instead of returning wrong bytes', async () => {
    const mockFetch = async () =>
      new Response(CT.slice(0, 500), {
        status: 206,
        headers: { 'Content-Range': `bytes 0-499/${CT.length}` },
      });
    const err = await withFetch(mockFetch, async () =>
      read((await fetchPayload('K7QM3XPA', CT.length, { range: { byteStart: 1000, byteEnd: 1999 }, sleep: noWait })).body).catch(
        (e) => e,
      ),
    );
    expect(err.name).toBe('NetworkError');
  });
});

describe('a big download when one of its ranges is refused', () => {
  it('reports the refusal, not the ranges it cancelled because of it', async () => {
    const plainSize = 16 * CHUNK_PT;
    const ctSize = ctLen(plainSize);
    const keys = await deriveKeys('7XK2QF9MPR4TW8ZDH3NV', new Uint8Array(16));
    const g = globalThis as Record<string, unknown>;
    const realFetch = g.fetch;
    const posted: Record<string, unknown>[] = [];
    // The last range is gone. The others never answer, until they are cancelled.
    g.fetch = (_url: unknown, init: RequestInit) =>
      new Headers(init.headers).get('Range')!.endsWith(`-${ctSize - 1}`)
        ? Promise.resolve(new Response(null, { status: 404 }))
        : new Promise((_, reject) => init.signal!.addEventListener('abort', () => reject(init.signal!.reason)));
    g.postMessage = (m: Record<string, unknown>) => posted.push(m);
    const access = { truncate() {}, close() {} };
    Object.defineProperty(g.navigator as object, 'storage', {
      configurable: true,
      value: { getDirectory: async () => ({ getFileHandle: async () => ({ createSyncAccessHandle: async () => access }) }) },
    });
    try {
      const share = { id: 'K7QM3XPA', info: { ctSize }, keys, manifest: { size: plainSize } };
      const failed = await saveToBlob(share, () => {}, new AbortController().signal).catch((e) => e);
      expect(downloadError(failed)).toBe(httpError(404));

      vi.resetModules(); // The worker sets onmessage when it loads, and an earlier test removed it.
      g.onmessage = null;
      await import('../../public/save-worker.js');
      await (g.onmessage as unknown as (e: unknown) => Promise<void>)({
        data: { id: 'K7QM3XPA', key: keys.payload, ctSize, plainSize, file: 'f' },
      });
      expect(posted.at(-1)).toMatchObject({ status: 404 });
    } finally {
      g.fetch = realFetch;
      delete g.postMessage;
      delete g.onmessage;
      delete (g.navigator as Record<string, unknown>).storage;
    }
  });
});

describe('photos in a share', () => {
  const day = new Date(2026, 11, 9);
  const zipOf = (names: string[], extra = {}) => ({
    name: 'Odin files.zip',
    zipped: true,
    fileCount: names.length,
    files: names.map((path) => ({ path, size: 1 })),
    ...extra,
  });

  it('names the stock zip after what is in it and the date, and keeps any other name', () => {
    expect(saveName(zipOf(['a.jpg', 'b.HEIC', 'c.png']), day)).toBe('3 photos 2026-12-09.zip');
    expect(saveName(zipOf(['a.jpg', 'b.mov']), day)).toBe('2 files 2026-12-09.zip');
    expect(saveName(zipOf(['a.jpg', 'b.pdf']), day)).toBe('2 files 2026-12-09.zip');
    expect(saveName(zipOf(['a.jpg', 'b.jpg'], { name: 'Holiday.zip' }), day)).toBe('Holiday.zip');
    expect(saveName({ name: 'a.jpg', zipped: false }, day)).toBe('a.jpg');
  });

  it('treats a share as photos only when every file is one', () => {
    expect(onlyMedia(zipOf(['a.jpg', 'b.mp4']))).toBe(true);
    expect(onlyMedia(zipOf(['a.jpg', 'b.pdf']))).toBe(false);
    expect(onlyMedia(zipOf(['a.jpg', 'b.svg']))).toBe(false); // SVG can hold scripts.
    expect(onlyMedia(zipOf(['a.jpg'], { fileCount: 900 }))).toBe(false); // The list was cut short.
    expect(onlyMedia({ name: 'a.jpg', zipped: false })).toBe(true);
    expect(onlyMedia({ name: 'jpg', zipped: false })).toBe(false);
  });

  it('takes the photos out of a zip the front page made, byte for byte', async () => {
    const files = [
      new File(['first photo'], 'été.jpg'),
      new File(['some notes'], 'notes.txt'),
      new File([''], 'empty.png'),
      new File(['a video'], 'clip.MOV'),
    ];
    const media = await zipMedia(await zipFiles(files.map((file) => ({ file, path: file.name }))));
    expect(media.map((f: File) => [f.name, f.type])).toEqual([
      ['été.jpg', 'image/jpeg'],
      ['empty.png', 'image/png'],
      ['clip.MOV', 'video/quicktime'],
    ]);
    expect(await Promise.all(media.map((f: File) => f.text()))).toEqual(['first photo', '', 'a video']);
  });

  it('finds nothing in a file that is not a whole zip', async () => {
    const zip = await zipFiles([
      { file: new File(['x'], 'a.jpg'), path: 'a.jpg' },
      { file: new File(['y'], 'b.jpg'), path: 'b.jpg' },
    ]);
    expect(await zipMedia(new Blob(['not a zip']))).toEqual([]);
    expect(await zipMedia(new Blob([]))).toEqual([]);
    expect(await zipMedia(zip.slice(60))).toEqual([]);
  });

  it('rejects hostile zips: huge directory, zip64 sentinels, overlap bombs, encrypted/mismatched entries and spoofed dirs', async () => {
    // 1. Huge dirSize (> 16 MiB) must bail without allocating the central directory.
    const eocdHuge = new Uint8Array(22);
    const dvHuge = new DataView(eocdHuge.buffer);
    dvHuge.setUint32(0, 0x06054b50, true);
    dvHuge.setUint16(8, 1, true);
    dvHuge.setUint16(10, 1, true);
    dvHuge.setUint32(12, 64 * 1024 * 1024, true); // 64 MiB dirSize
    dvHuge.setUint32(16, 0, true);
    const fakeGiantZip = {
      size: 100 * 1024 * 1024,
      slice(from: number, to: number) {
        if (to - from > 1024 * 1024) throw new Error('tried to allocate huge central directory');
        return new Blob([eocdHuge]);
      },
    };
    expect(await zipMedia(fakeGiantZip as unknown as Blob)).toEqual([]);

    // 2. Overlapping-entry zip bomb: 20 entries all pointing to the same 100-byte payload (2000 > dirAt).
    const payload = new Uint8Array(100).fill(0xab);
    const nameBytes = new TextEncoder().encode('bomb.jpg');
    const local = new Uint8Array(30 + nameBytes.length + payload.length);
    const ldv = new DataView(local.buffer);
    ldv.setUint32(0, 0x04034b50, true);
    ldv.setUint32(18, payload.length, true);
    ldv.setUint32(22, payload.length, true);
    ldv.setUint16(26, nameBytes.length, true);
    local.set(nameBytes, 30);
    local.set(payload, 30 + nameBytes.length);

    const cdParts: Uint8Array[] = [];
    for (let i = 0; i < 20; i++) {
      const cd = new Uint8Array(46 + nameBytes.length);
      const cdv = new DataView(cd.buffer);
      cdv.setUint32(0, 0x02014b50, true);
      cdv.setUint32(20, payload.length, true);
      cdv.setUint32(24, payload.length, true);
      cdv.setUint16(28, nameBytes.length, true);
      cdv.setUint32(42, 0, true); // all point at offset 0
      cd.set(nameBytes, 46);
      cdParts.push(cd);
    }
    const cdSize = cdParts.reduce((n, p) => n + p.length, 0);
    const eocdBomb = new Uint8Array(22);
    const edv = new DataView(eocdBomb.buffer);
    edv.setUint32(0, 0x06054b50, true);
    edv.setUint16(8, 20, true);
    edv.setUint16(10, 20, true);
    edv.setUint32(12, cdSize, true);
    edv.setUint32(16, local.length, true);
    expect(await zipMedia(new Blob([local, ...cdParts, eocdBomb]))).toEqual([]);

    // 3. Encrypted entry, compSize mismatch, directory entry "dir.jpg/", duplicate names, and EOCD signature in comment.
    const makeEntry = (name: string, data: Uint8Array, { flags = 0, compSize = data.length, uncompSize = data.length } = {}) => {
      const nb = new TextEncoder().encode(name);
      const lh = new Uint8Array(30 + nb.length + data.length);
      const ld = new DataView(lh.buffer);
      ld.setUint32(0, 0x04034b50, true);
      ld.setUint16(6, flags, true);
      ld.setUint32(18, compSize, true);
      ld.setUint32(22, uncompSize, true);
      ld.setUint16(26, nb.length, true);
      lh.set(nb, 30);
      lh.set(data, 30 + nb.length);
      return { nb, lh, flags, compSize, uncompSize };
    };
    const specs = [
      makeEntry('a/pic.jpg', new TextEncoder().encode('one')),
      makeEntry('b/pic.jpg', new TextEncoder().encode('two')),
      makeEntry('secret.jpg', new TextEncoder().encode('enc'), { flags: 1 }),
      makeEntry('mismatch.jpg', new TextEncoder().encode('bad'), { compSize: 1, uncompSize: 3 }),
      makeEntry('folder.jpg/', new Uint8Array(0)),
    ];
    let offset = 0;
    const locals: Uint8Array[] = [];
    const cds: Uint8Array[] = [];
    for (const s of specs) {
      locals.push(s.lh);
      const cd = new Uint8Array(46 + s.nb.length);
      const cdv = new DataView(cd.buffer);
      cdv.setUint32(0, 0x02014b50, true);
      cdv.setUint16(8, s.flags, true);
      cdv.setUint32(20, s.compSize, true);
      cdv.setUint32(24, s.uncompSize, true);
      cdv.setUint16(28, s.nb.length, true);
      cdv.setUint32(42, offset, true);
      cd.set(s.nb, 46);
      cds.push(cd);
      offset += s.lh.length;
    }
    const comment = new Uint8Array([0x50, 0x4b, 0x05, 0x06, 0, 0]); // fake EOCD bytes inside zip comment
    const eocd = new Uint8Array(22 + comment.length);
    const eodv = new DataView(eocd.buffer);
    eodv.setUint32(0, 0x06054b50, true);
    eodv.setUint16(8, specs.length, true);
    eodv.setUint16(10, specs.length, true);
    eodv.setUint32(12, cds.reduce((n, p) => n + p.length, 0), true);
    eodv.setUint32(16, offset, true);
    eodv.setUint16(20, comment.length, true);
    eocd.set(comment, 22);

    const media = await zipMedia(new Blob([...locals, ...cds, eocd]));
    expect(media.map((f: File) => f.name)).toEqual(['pic.jpg', 'pic (1).jpg']);
    expect(await Promise.all(media.map((f: File) => f.text()))).toEqual(['one', 'two']);
  });
});

describe('one-download links in the receive page', () => {
  it('shows the used-up message on open instead of the typo-check 404, and surfaces in_use with retry', async () => {
    const g = globalThis as Record<string, any>;
    const saved = {
      document: g.document,
      location: g.location,
      history: g.history,
      sessionStorage: g.sessionStorage,
      addEventListener: g.addEventListener,
      removeEventListener: g.removeEventListener,
      fetch: g.fetch,
    };
    const makeEl = () => {
      const listeners = new Map<string, ((ev: any) => void)[]>();
      const attrs = new Map<string, string>();
      const el: any = {
        hidden: false,
        disabled: false,
        value: '',
        textContent: '',
        className: '',
        href: '',
        onclick: null,
        focus() {},
        select() {},
        replaceChildren() {},
        append() {},
        querySelector: () => makeEl(),
        setAttribute: (k: string, v: string) => attrs.set(k, String(v)),
        getAttribute: (k: string) => attrs.get(k) ?? null,
        removeAttribute: (k: string) => attrs.delete(k),
        addEventListener: (t: string, fn: (ev: any) => void) => listeners.set(t, [...(listeners.get(t) ?? []), fn]),
        dispatch: (t: string, ev: any = {}) => {
          for (const fn of listeners.get(t) ?? []) fn({ type: t, preventDefault() {}, ...ev });
        },
      };
      return el;
    };
    const ids = [
      'code-form', 'code', 'card', 'retry', 'report-form', 'report-open', 'report-status', 'report-send',
      'report-cancel', 'status', 'download', 'cancel', 'copy-link', 'get-app', 'open-app', 'photos-save',
      'photos', 'photos-more', 'photos-zip', 'photo-list',
    ];
    async function openWith(href: string, res: () => Response) {
      const els = new Map(ids.map((id) => [id, makeEl()]));
      const u = new URL(href);
      g.document = {
        visibilityState: 'visible',
        documentElement: { lang: 'en' },
        getElementById: (id: string) => els.get(id) ?? makeEl(),
        createElement: () => makeEl(),
        querySelectorAll: () => [],
        addEventListener() {},
      };
      g.location = { href: u.href, origin: u.origin, pathname: u.pathname, hash: u.hash, reload() {} };
      g.history = { replaceState() {} };
      g.sessionStorage = { getItem: () => null, setItem() {} };
      g.addEventListener = () => {};
      g.removeEventListener = () => {};
      g.fetch = async () => res();
      vi.resetModules();
      await import('../../public/receive.js');
      await expect.poll(() => els.get('status').textContent).not.toMatch(/^(|Opening…|Unlocking…)$/);
      return els;
    }
    try {
      const usedEls = await openWith('https://odin.prismwalls.com/d/K7QM3XPA#7XK2QF9MPR4TW8ZDH3NV', () =>
        new Response(JSON.stringify({ error: 'used' }), { status: 404, headers: { 'Content-Type': 'application/json' } }),
      );
      expect(usedEls.get('status').textContent).toBe(httpError(404, 'used'));
      expect(usedEls.get('retry').hidden).toBe(true);

      const goneEls = await openWith('https://odin.prismwalls.com/d/K7QM3XPA#7XK2QF9MPR4TW8ZDH3NV', () =>
        new Response(JSON.stringify({ error: 'not found' }), { status: 404, headers: { 'Content-Type': 'application/json' } }),
      );
      expect(goneEls.get('status').textContent).toBe(httpError(404));

      const inUseEls = await openWith('https://odin.prismwalls.com/d/K7QM3XPA#7XK2QF9MPR4TW8ZDH3NV', () =>
        new Response(JSON.stringify({ error: 'in_use' }), { status: 429, headers: { 'Content-Type': 'application/json' } }),
      );
      expect(inUseEls.get('status').textContent).toBe(httpError(429, 'in_use'));
      expect(inUseEls.get('retry').hidden).toBe(false);
    } finally {
      for (const [k, v] of Object.entries(saved)) {
        if (v === undefined) delete g[k];
        else g[k] = v;
      }
    }
  });

  it('surfaces 429 in_use and 404 used across Blob, file picker, OPFS worker and resumed fetchPayload, and never sends a token for normal links', async () => {
    const plainSize = 16 * CHUNK_PT;
    const ctSize = ctLen(plainSize);
    const keys = await deriveKeys('7XK2QF9MPR4TW8ZDH3NV', new Uint8Array(16));
    const g = globalThis as Record<string, any>;
    const realFetch = g.fetch;
    const seenTokens: (string | null)[] = [];
    try {
      for (const [status, code] of [
        [429, 'in_use'],
        [404, 'used'],
      ] as const) {
        const mockRefusal = (_url: unknown, init: RequestInit) => {
          seenTokens.push(new Headers(init.headers).get('X-Odin-Download'));
          return Promise.resolve(
            new Response(JSON.stringify({ error: code }), { status, headers: { 'Content-Type': 'application/json' } }),
          );
        };
        g.fetch = mockRefusal;
        const share = { id: 'K7QM3XPA', info: { ctSize, once: true }, keys, manifest: { size: plainSize }, token: 'a'.repeat(64) };

        // Blob (parallel)
        const blobErr = await saveToBlob(share, () => {}, new AbortController().signal).catch((e) => e);
        expect(downloadError(blobErr)).toBe(httpError(status, code));

        // File picker (parallel WritableStream)
        const pickerSink = new WritableStream({ write() {} });
        const pickerErr = await pipeDecrypted(share, () => {}, new AbortController().signal, pickerSink).catch((e) => e);
        expect(downloadError(pickerErr)).toBe(httpError(status, code));

        // OPFS worker
        const posted: Record<string, unknown>[] = [];
        g.postMessage = (m: Record<string, unknown>) => posted.push(m);
        const access = { truncate() {}, close() {} };
        Object.defineProperty(g.navigator as object, 'storage', {
          configurable: true,
          value: { getDirectory: async () => ({ getFileHandle: async () => ({ createSyncAccessHandle: async () => access }) }) },
        });
        vi.resetModules();
        g.onmessage = null;
        await import('../../public/save-worker.js');
        await (g.onmessage as (e: unknown) => Promise<void>)({
          data: { id: 'K7QM3XPA', key: keys.payload, ctSize, plainSize, file: 'f', token: 'a'.repeat(64) },
        });
        expect(posted.at(-1)).toMatchObject({ status, code });
        expect(downloadError(posted.at(-1))).toBe(httpError(status, code));

        // Mid-stream resume refusal (single fetchPayload drops partway, then server refuses resume)
        let call = 0;
        let sentFirst = false;
        g.fetch = (_url: unknown, init: RequestInit) => {
          seenTokens.push(new Headers(init.headers).get('X-Odin-Download'));
          if (++call === 1) {
            return Promise.resolve(
              new Response(
                new ReadableStream({
                  pull(c) {
                    if (sentFirst) return c.error(new Error('drop'));
                    sentFirst = true;
                    c.enqueue(new Uint8Array(100));
                  },
                }),
                { status: 200 },
              ),
            );
          }
          return Promise.resolve(
            new Response(JSON.stringify({ error: code }), { status, headers: { 'Content-Type': 'application/json' } }),
          );
        };
        const res = await fetchPayload('K7QM3XPA', 1000, { token: 'a'.repeat(64), sleep: async () => {} });
        const reader = res.body.getReader();
        await reader.read();
        const resumeErr = await reader.read().catch((e: unknown) => e);
        expect(downloadError(resumeErr)).toBe(httpError(status, code));
      }

      // Every one-download request carried the token.
      expect(seenTokens.every((tok) => tok === 'a'.repeat(64))).toBe(true);

      // Normal link (token: null) never sends X-Odin-Download.
      const normalHeaders: (string | null)[] = [];
      g.fetch = (_url: unknown, init: RequestInit) => {
        normalHeaders.push(new Headers(init.headers).get('X-Odin-Download'));
        return Promise.resolve(new Response(null, { status: 404 }));
      };
      await fetchPayload('K7QM3XPA', 100, { token: null, sleep: async () => {} }).catch(() => {});
      expect(normalHeaders).toEqual([null]);
    } finally {
      g.fetch = realFetch;
      delete g.postMessage;
      delete g.onmessage;
      delete (g.navigator as Record<string, unknown>).storage;
    }
  });
});

describe('a code with no files behind it', () => {
  const secret = 'tiger-taco-squad-bunch-latch';

  it('asks people to read typed words back, and shows the words', () => {
    const message = notFound(secret, 'Tiger taco squad bunch latch');
    expect(message).toContain('“tiger taco squad bunch latch”');
    expect(message).toMatch(/Read them back to the sender first/);
    expect(notFound('7XK2QF9MPR4TW8ZDH3NV', 'K7QM3XPA-7XK2-QF9M-PR4T-W8ZD-H3NV')).toMatch(/Check it with the sender first/);
  });

  it('says the same for words typed on the front page, which arrive as a link', () => {
    expect(notFound(secret, `https://odin.prismwalls.com/d/#${secret}`)).toBe(notFound(secret, 'tiger taco squad bunch latch'));
  });

  it('says a link with an id has ended, because nobody types those', () => {
    expect(notFound('7XK2QF9MPR4TW8ZDH3NV', 'https://odin.prismwalls.com/d/K7QM3XPA#7XK2QF9MPR4TW8ZDH3NV')).toBe(httpError(404));
    // A used one-download link was found, so its words are right.
    expect(notFound(secret, 'tiger taco squad bunch latch', 'used')).toBe(httpError(404, 'used'));
    expect(notFound(secret, 'tiger taco squad bunch latch', 'not found')).toContain('tiger taco squad bunch latch');
  });
});

describe('languages', () => {
  const table = TEXT as Record<string, Record<string, string>>;
  const holes = (s: string) => (s.match(/\{\w+\}/g) ?? []).sort();

  it('picks the first browser language the page has, else English', () => {
    expect(pickLanguage(['de-DE', 'es-MX', 'en'])).toBe('es');
    expect(pickLanguage(['en-GB', 'hi'])).toBe('en');
    expect(pickLanguage(['pt-BR'])).toBe('pt');
    expect(pickLanguage(['de', 'ja'])).toBe('en');
    expect(pickLanguage(undefined)).toBe('en');
  });

  it('has every text of the page in every language, with the same blanks', async () => {
    const get = async (path: string) => (await SELF.fetch(`${BASE}${path}`)).text();
    const literal = `('(?:[^'\\\\]|\\\\.)*'|"[^"]*")`;
    const used = new Set([MISSING_SECRET, "That code doesn't match this file.", 'almost done', 'Waiting for the network…']);
    for (const [path, call] of [
      ['/receive.js', '\\bt'],
      ['/odin-v3.js', 'codeError'],
    ]) {
      for (const m of (await get(path)).matchAll(new RegExp(`${call}\\(\\s*${literal}`, 'g'))) used.add(m[1].slice(1, -1));
    }
    const html = (await get('/d/')).replace(/<!--[\s\S]*?-->|<noscript>[\s\S]*?<\/noscript>/g, '');
    for (const m of html.matchAll(/>([^<]+)<|aria-label="([^"]+)"/g)) used.add((m[1] ?? m[2]).trim());
    used.delete('');
    used.delete('Odin');
    expect(used.size).toBeGreaterThan(80);

    expect(Object.keys(table).sort()).toEqual([...LANGUAGES].sort());
    for (const [code, texts] of Object.entries(table)) {
      expect([...used].filter((text) => !texts[text]), code).toEqual([]);
      for (const [english, text] of Object.entries(texts)) expect(holes(text), `${code}: ${english}`).toEqual(holes(english));
    }
  });

  it('speaks the chosen language in messages, times and progress', () => {
    const now = Date.parse('2026-12-15T00:00:00Z');
    try {
      setLanguage('es', table.es);
      expect(t('{n} photos', { n: 3 })).toBe('3 fotos');
      expect(t('toString')).toBe('toString');
      expect(t('constructor', { toString: 'ignored' })).toBe('constructor');
      expect(expiresIn('2026-12-15T03:00:00Z', now)).toContain('dentro de 3 horas');
      expect(translateProgress('1.0 MB of 2.0 MB · 1.0 MB/s · about 2 min left')).not.toMatch(/ of |about|left/);
      expect(downloadError(new TypeError('Load failed'))).toBe(
        table.es['The connection dropped. Keep this page open and tap Download to try again.'],
      );
    } finally {
      setLanguage('en');
    }
    expect(translateProgress('1.0 MB of 2.0 MB · 1.0 MB/s · about 2 min left')).toBe(
      '1.0 MB of 2.0 MB · 1.0 MB/s · about 2 min left',
    );
    expect(t('"{word}": did you mean {options}?', { word: 'tigr', options: ['tiger', 'timer'] })).toBe(
      '"tigr": did you mean tiger or timer?',
    );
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

  it('parseShareCode reads a link that ends a sentence, as it did before split links', () => {
    const v3 = { id: 'K7QM3XPA', secret: '7XK2QF9MPR4TW8ZDH3NV' };
    const split = { id: 'K7QM3XPA', secret: 'AAAAAAAAAAAAAAAAAAAAAA' };
    for (const tail of ['.', ',', ')', '!', '?).']) {
      expect(parseShareCode(`see https://odin.prismwalls.com/d/${v3.id}#${v3.secret}${tail}`)).toEqual(v3);
      expect(parseShareCode(`(https://odin.prismwalls.com/d/${split.id}#${split.secret}${tail}`)).toEqual(split);
    }
    expect(() => parseShareCode(`https://odin.prismwalls.com/d/${split.id}#${split.secret}==`)).toThrow();
  });

  it('parseShareCode accepts uppercase /D/ share links identically to lowercase /d/', () => {
    const id = 'K7QM3XPA';
    const secret = '7XK2QF9MPR4TW8ZDH3NV';
    expect(parseShareCode(`HTTPS://ODIN.PRISMWALLS.COM/D/${id}#${secret}`)).toEqual(
      parseShareCode(`https://odin.prismwalls.com/d/${id}#${secret}`),
    );
  });
});
