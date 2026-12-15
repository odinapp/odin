import type { Env } from './types';
import { handleConfig } from './handlers/config';
import { handleComplete, handleDelete, handleInit, handlePart } from './handlers/uploads';
import { handleInfo, handlePayload } from './handlers/files';
import { handleAssetLinks, handlePage, handleStatic, STATIC_FILES } from './handlers/web';
import { jsonError } from './lib/response';

export default {
  async fetch(req: Request, env: Env): Promise<Response> {
    const path = new URL(req.url).pathname;
    const method = req.method;
    let m: RegExpExecArray | null;

    if (path === '/api/v3/config' && method === 'GET') return handleConfig();
    if (path === '/api/v3/uploads' && method === 'POST') return handleInit(req, env);
    if ((m = /^\/api\/v3\/uploads\/([0-9A-Z]{8})\/parts\/(\d+)$/.exec(path)) && method === 'PUT') {
      return handlePart(req, env, m[1], m[2]);
    }
    if ((m = /^\/api\/v3\/uploads\/([0-9A-Z]{8})\/complete$/.exec(path)) && method === 'POST') {
      return handleComplete(req, env, m[1]);
    }
    if ((m = /^\/api\/v3\/uploads\/([0-9A-Z]{8})$/.exec(path)) && method === 'DELETE') {
      return handleDelete(req, env, m[1]);
    }
    if ((m = /^\/api\/v3\/files\/([0-9A-Z]{8})$/.exec(path)) && method === 'GET') {
      return handleInfo(req, env, m[1]);
    }
    if ((m = /^\/api\/v3\/files\/([0-9A-Z]{8})\/payload$/.exec(path)) && method === 'GET') {
      return handlePayload(req, env, m[1]);
    }
    if (/^\/d\/[0-9A-Za-z]{8}$/.test(path) && method === 'GET') return handlePage(req, env);
    if (STATIC_FILES.has(path) && method === 'GET') return handleStatic(req, env, path);
    if (path === '/.well-known/assetlinks.json' && method === 'GET') return handleAssetLinks(env);
    return jsonError(404, 'not found');
  },
};
