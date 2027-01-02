import type { Env } from './types';
import { handleConfig } from './handlers/config';
import { handleAdminTakedown } from './handlers/admin';
import { handleComplete, handleDelete, handleInit, handlePart, handleSingleUpload, handleStatus } from './handlers/uploads';
import { handleReport } from './handlers/reports';
import { handleInfo, handlePayload, handleReceived } from './handlers/files';
import { handleV4Events, handleV4Info, handleV4Init, handleV4ManifestPut, handleV4Oprf, handleV4PartAck, handleV4PartGet, handleV4PartPut } from './handlers/v4';
import { handleAppleAppSiteAssociation, handleAssetLinks, handlePage, handleStatic, STATIC_FILES } from './handlers/web';
import { count } from './lib/metrics';
import { jsonError } from './lib/response';

export { FreeQuota } from './lib/quota';
export { ShareDO } from './lib/share_do';
export { ShareState } from './lib/share_state';

const DEFAULT_CSP = "default-src 'none'; frame-ancestors 'none'";

async function withSecurityHeaders(res: Response, method: string): Promise<Response> {
  // Never re-wrap a 101 Switching Protocols WebSocket upgrade response.
  if (res.status === 101 || res.webSocket) return res;
  const headers = new Headers(res.headers);
  if (!headers.has('X-Content-Type-Options')) headers.set('X-Content-Type-Options', 'nosniff');
  if (!headers.has('Referrer-Policy')) headers.set('Referrer-Policy', 'no-referrer');
  if (!headers.has('Content-Security-Policy')) headers.set('Content-Security-Policy', DEFAULT_CSP);
  const noBody = method === 'HEAD' || res.status === 204 || res.status === 205 || res.status === 304;
  if (noBody && res.body) await res.body.cancel().catch(() => {});
  return new Response(noBody ? null : res.body, { status: res.status, statusText: res.statusText, headers });
}

async function route(req: Request, env: Env, ctx: ExecutionContext): Promise<Response> {
  const path = new URL(req.url).pathname;
  const method = req.method;
  let m: RegExpExecArray | null;

  if (path === '/api/v3/config' && (method === 'GET' || method === 'HEAD')) return handleConfig(env);
  if (path === '/api/v3/reports' && method === 'POST') return handleReport(req, env, ctx);
  if (path === '/api/v3/uploads/single' && method === 'POST') return handleSingleUpload(req, env, ctx);
  if (path === '/api/v3/uploads' && method === 'POST') return handleInit(req, env, ctx);
  if ((m = /^\/api\/v3\/uploads\/([0-9A-Z]{8}(?:[0-9A-Z]{8})?)\/parts\/(\d+)$/.exec(path)) && method === 'PUT') {
    return handlePart(req, env, m[1], m[2]);
  }
  if ((m = /^\/api\/v3\/uploads\/([0-9A-Z]{8}(?:[0-9A-Z]{8})?)\/complete$/.exec(path)) && method === 'POST') {
    return handleComplete(req, env, m[1]);
  }
  if ((m = /^\/api\/v3\/uploads\/([0-9A-Z]{8}(?:[0-9A-Z]{8})?)$/.exec(path)) && method === 'DELETE') {
    return handleDelete(req, env, m[1]);
  }
  if ((m = /^\/api\/v3\/uploads\/([0-9A-Z]{8}(?:[0-9A-Z]{8})?)$/.exec(path)) && method === 'GET') {
    return handleStatus(req, env, m[1]);
  }
  if ((m = /^\/api\/v3\/files\/([0-9A-Z]{8}(?:[0-9A-Z]{8})?)$/.exec(path)) && method === 'GET') {
    return handleInfo(req, env, ctx, m[1]);
  }
  if ((m = /^\/api\/v3\/files\/([0-9A-Z]{8}(?:[0-9A-Z]{8})?)\/payload$/.exec(path)) && method === 'GET') {
    return handlePayload(req, env, ctx, m[1]);
  }
  if ((m = /^\/api\/v3\/files\/([0-9A-Z]{8}(?:[0-9A-Z]{8})?)\/received$/.exec(path)) && method === 'POST') {
    return handleReceived(req, env, ctx, m[1]);
  }
  if ((m = /^\/api\/v3\/admin\/takedown\/([0-9A-Z]{8}(?:[0-9A-Z]{8})?)$/.exec(path)) && (method === 'GET' || method === 'DELETE')) {
    return handleAdminTakedown(req, env, m[1]);
  }
  if (path === '/api/v4/shares' && method === 'POST') return handleV4Init(req, env, ctx);
  if ((m = /^\/api\/v4\/shares\/([0-9A-Z]{8}(?:[0-9A-Z]{8})?)$/.exec(path)) && method === 'GET') {
    return handleV4Info(req, env, m[1]);
  }
  if ((m = /^\/api\/v4\/shares\/([0-9A-Z]{8}(?:[0-9A-Z]{8})?)\/parts\/(\d+)$/.exec(path))) {
    if (method === 'PUT') return handleV4PartPut(req, env, m[1], m[2]);
    if (method === 'GET') return handleV4PartGet(req, env, ctx, m[1], m[2]);
  }
  if ((m = /^\/api\/v4\/shares\/([0-9A-Z]{8}(?:[0-9A-Z]{8})?)\/parts\/(\d+)\/ack$/.exec(path)) && method === 'POST') {
    return handleV4PartAck(req, env, m[1], m[2]);
  }
  if ((m = /^\/api\/v4\/shares\/([0-9A-Z]{8}(?:[0-9A-Z]{8})?)\/events$/.exec(path)) && method === 'GET') {
    return handleV4Events(req, env, m[1]);
  }
  if ((m = /^\/api\/v4\/shares\/([0-9A-Z]{8}(?:[0-9A-Z]{8})?)\/manifest$/.exec(path)) && method === 'PUT') {
    return handleV4ManifestPut(req, env, m[1]);
  }
  if ((m = /^\/api\/v4\/shares\/([0-9A-Z]{8}(?:[0-9A-Z]{8})?)\/oprf$/.exec(path)) && method === 'POST') {
    return handleV4Oprf(req, env, m[1]);
  }
  const page = method === 'GET' || method === 'HEAD';
  if (path === '/' && page) {
    if (method === 'GET') count(req, env, 'home');
    return handlePage(req, env, '/home');
  }
  // /d/ alone carries a words code in the fragment; /d/<id> an older v3 code. /d shows the code form.
  if (page && /^\/d(\/([0-9A-Za-z]{8})?)?$/i.test(path)) return handlePage(req, env);
  if ((path === '/privacy' || path === '/terms') && page) return handlePage(req, env, path);
  if (STATIC_FILES.has(path) && method === 'GET') return handleStatic(req, env, path);
  if (path === '/.well-known/assetlinks.json' && method === 'GET') return handleAssetLinks(env);
  if (path === '/.well-known/apple-app-site-association' && method === 'GET') return handleAppleAppSiteAssociation();
  // Any other page path gets the receive page with a 404 status: it explains, and still takes a pasted link.
  if (page && !/^\/(api|\.well-known)\//.test(path)) return handlePage(req, env, '/receive', 404);
  return jsonError(404, 'not found');
}

export default {
  async fetch(req: Request, env: Env, ctx: ExecutionContext): Promise<Response> {
    let res: Response;
    try {
      res = await route(req, env, ctx);
    } catch (e) {
      console.error('unhandled', e);
      res = jsonError(500, 'internal error');
    }
    if (res.status >= 500) count(req, env, 'error', { detail: String(res.status) });
    return withSecurityHeaders(res, req.method);
  },
};
