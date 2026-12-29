import type { Env } from '../types';
import { jsonError } from '../lib/response';

export const PAGE_CSP =
  "default-src 'none'; script-src 'self' 'wasm-unsafe-eval'; style-src 'self'; font-src 'self'; connect-src 'self'; img-src data:; " +
  "base-uri 'none'; form-action 'none'; frame-ancestors 'none'";

/** The front page sends files, like the receive page opens them. It also shows its own icon. */
export const HOME_CSP = PAGE_CSP.replace('img-src data:', "img-src 'self' data:");

// The only files in public/ that are served. Everything else (dotfiles, future additions) stays private.
export const STATIC_FILES = new Set([
  '/receive.js',
  '/receive-text.js',
  '/format.js',
  '/receive.css',
  '/odin-v3.js',
  '/words.js',
  '/argon2.js',
  '/argon2-worker.js',
  '/save-worker.js',
  '/home.js',
  '/send.js',
  '/qr.js',
  '/home.css',
  '/scene.js',
  '/archivo-800.woff2',
  '/onest-500.woff2',
  '/onest-700.woff2',
  '/icon.png',
  '/og.png',
]);

// A worker runs under the CSP of its own script response, not the page's. The save worker fetches the
// payload and imports odin-v3.js, so it needs these two; the baseline default-src 'none' would block both.
export const WORKER_CSP = "default-src 'none'; script-src 'self'; connect-src 'self'";
// The Argon2 worker imports /argon2.js and compiles its embedded WebAssembly; it makes no network requests.
export const ARGON2_WORKER_CSP = "default-src 'none'; script-src 'self' 'wasm-unsafe-eval'";

const RAW_SHA256 = /^[0-9A-F]{64}$/;
const COLON_SHA256 = /^[0-9A-F]{2}(:[0-9A-F]{2}){31}$/;

export function parseFingerprints(raw: string | undefined): string[] {
  const seen = new Set<string>();
  const out: string[] = [];
  for (const part of (raw ?? '').split(',')) {
    let s = part.trim().replace(/^sha256:\s*/i, '').trim().toUpperCase();
    if (!s) continue;
    if (RAW_SHA256.test(s)) s = s.match(/../g)!.join(':');
    if (!COLON_SHA256.test(s) || seen.has(s)) continue;
    seen.add(s);
    out.push(s);
  }
  return out;
}

/**
 * The front page for /, the receive page for /d and /d/:id (the page reads the secret from the fragment, which
 * never reaches the server), GET/HEAD /privacy and /terms, and, with status 404, any other page path so people land on a real page.
 */
export async function handlePage(req: Request, env: Env, page = '/receive', status = 200): Promise<Response> {
  const unavailable = page === '/receive' ? 'receive page unavailable' : 'page unavailable';
  if (!env.ASSETS) return jsonError(500, unavailable);
  // "/receive" because the default html_handling serves receive.html there and redirects "/receive.html".
  const res = await env.ASSETS.fetch(new Request(new URL(page, req.url), { method: 'GET' }));
  if (res.status !== 200) {
    await res.body?.cancel();
    return jsonError(500, unavailable);
  }
  if (req.method === 'HEAD') await res.body?.cancel();
  const out = new Response(req.method === 'HEAD' ? null : res.body, { status, headers: res.headers });
  out.headers.delete('ETag');
  out.headers.set('Content-Security-Policy', page === '/home' ? HOME_CSP : PAGE_CSP);
  out.headers.set('Referrer-Policy', 'no-referrer');
  out.headers.set('X-Content-Type-Options', 'nosniff');
  out.headers.set('X-Frame-Options', 'DENY');
  out.headers.set('Cross-Origin-Opener-Policy', 'same-origin');
  // no-transform: Cloudflare adds its analytics script to HTML pages on this domain unless the page says not to.
  out.headers.set('Cache-Control', 'no-store, no-transform');
  return out;
}

export async function handleStatic(req: Request, env: Env, path: string): Promise<Response> {
  if (!env.ASSETS) return jsonError(500, 'asset unavailable');
  const headers = new Headers();
  for (const name of ['If-None-Match', 'If-Modified-Since']) {
    const value = req.headers.get(name);
    if (value !== null) headers.set(name, value);
  }
  const res = await env.ASSETS.fetch(new Request(new URL(path, req.url), { method: 'GET', headers }));
  const out = new Response(res.status === 304 ? null : res.body, res);
  if (out.status === 200 || out.status === 304) {
    out.headers.set('X-Content-Type-Options', 'nosniff');
    out.headers.set('Cache-Control', 'no-cache'); // revalidate, so a fixed decrypter reaches browsers on the next load
    if (path === '/save-worker.js') out.headers.set('Content-Security-Policy', WORKER_CSP);
    if (path === '/argon2-worker.js') out.headers.set('Content-Security-Policy', ARGON2_WORKER_CSP);
  }
  return out;
}

/** Digital Asset Links for Android App Links. 404 until fingerprints are configured. */
export function handleAssetLinks(env: Env): Response {
  const fingerprints = parseFingerprints(env.ANDROID_CERT_SHA256);
  if (fingerprints.length === 0) return jsonError(404, 'not found');
  return Response.json(
    [
      {
        relation: ['delegate_permission/common.handle_all_urls'],
        target: { namespace: 'android_app', package_name: 'com.odin.odin', sha256_cert_fingerprints: fingerprints },
      },
    ],
    { headers: { 'Cache-Control': 'public, max-age=300' } },
  );
}

/** iOS universal links: share links open the Odin app when it is installed. */
export function handleAppleAppSiteAssociation(): Response {
  return Response.json(
    {
      applinks: {
        details: [{ appIDs: ['X2955Z4CKQ.com.hash.odin'], components: [{ '/': '/d/*' }, { '/': '/D/*' }] }],
      },
    },
    { headers: { 'Cache-Control': 'public, max-age=3600' } },
  );
}
