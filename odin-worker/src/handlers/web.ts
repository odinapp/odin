import type { Env } from '../types';
import { jsonError } from '../lib/response';

export const PAGE_CSP =
  "default-src 'none'; script-src 'self'; style-src 'self'; connect-src 'self'; img-src 'self' data:; " +
  "base-uri 'none'; form-action 'none'; frame-ancestors 'none'";

// The only files in public/ that are served. Everything else (dotfiles, future additions) stays private.
export const STATIC_FILES = new Set(['/receive.js', '/receive.css', '/odin-v3.js']);

async function asset(req: Request, env: Env, path: string): Promise<Response> {
  if (!env.ASSETS) return jsonError(500, 'ASSETS binding missing: add the [assets] block from wrangler.toml.example');
  const res = await env.ASSETS.fetch(new Request(new URL(path, req.url), req));
  return new Response(res.body, res);
}

/** GET /d/:id. The page reads the secret from the fragment, which never reaches the server. */
export async function handlePage(req: Request, env: Env): Promise<Response> {
  // "/receive" because the default html_handling serves receive.html there and redirects "/receive.html".
  const res = await asset(req, env, '/receive');
  if (res.status !== 200) return res;
  res.headers.delete('ETag');
  res.headers.set('Content-Security-Policy', PAGE_CSP);
  res.headers.set('Referrer-Policy', 'no-referrer');
  res.headers.set('X-Content-Type-Options', 'nosniff');
  res.headers.set('Cache-Control', 'no-store');
  return res;
}

export async function handleStatic(req: Request, env: Env, path: string): Promise<Response> {
  const res = await asset(req, env, path);
  res.headers.set('X-Content-Type-Options', 'nosniff');
  res.headers.set('Cache-Control', 'no-cache'); // revalidate, so a fixed decrypter reaches browsers on the next load
  return res;
}

/** Digital Asset Links for Android App Links. 404 until fingerprints are configured. */
export function handleAssetLinks(env: Env): Response {
  const fingerprints = (env.ANDROID_CERT_SHA256 ?? '')
    .split(',')
    .map((s) => s.trim())
    .filter(Boolean);
  if (fingerprints.length === 0) return jsonError(404, 'not found');
  return Response.json([
    {
      relation: ['delegate_permission/common.handle_all_urls'],
      target: { namespace: 'android_app', package_name: 'com.odin.odin', sha256_cert_fingerprints: fingerprints },
    },
  ]);
}
