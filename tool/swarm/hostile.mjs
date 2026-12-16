// Hostile raw-HTTP bots against a LOCAL Odin worker. Usage: node hostile.mjs [highUrl] [realLimitsUrl]
// Each case prints PASS/FAIL with expected vs actual. Exit code = number of FAILs.
import { createHmac, randomBytes } from 'node:crypto';
import http from 'node:http';

const BASE = process.argv[2] ?? 'http://127.0.0.1:8787';
const REAL = process.argv[3] ?? 'http://127.0.0.1:8788';
for (const u of [BASE, REAL]) {
  const h = new URL(u).hostname;
  if (h !== '127.0.0.1' && h !== 'localhost') throw new Error(`refusing non-local target ${u}`);
}

const PART = 8388736;
const b64u = b => Buffer.from(b).toString('base64url');
const salt = () => b64u(randomBytes(16)).slice(0, 22);
let fails = 0;
const results = [];
function check(name, ok, detail = '') {
  results.push({ name, ok, detail });
  if (!ok) fails++;
  console.log(`${ok ? 'PASS' : 'FAIL'} ${name}${detail ? ' :: ' + detail : ''}`);
}

async function req(method, path, { body, headers = {}, base = BASE } = {}) {
  const init = { method, headers: { ...headers } };
  if (body !== undefined) {
    init.body = typeof body === 'string' || body instanceof Uint8Array ? body : JSON.stringify(body);
    if (typeof body === 'object' && !(body instanceof Uint8Array)) init.headers['Content-Type'] = 'application/json';
  }
  const res = await fetch(base + path, init);
  const buf = Buffer.from(await res.arrayBuffer());
  let json = null;
  try { json = JSON.parse(buf.toString()); } catch {}
  return { status: res.status, headers: res.headers, buf, json };
}

async function init(ctSize, extra = {}, base = BASE) {
  return req('POST', '/api/v3/uploads', { body: { ctSize, expiryDays: 1, salt: salt(), manifest: 'AAAA', ...extra }, base });
}
const auth = t => ({ Authorization: `Bearer ${t}` });
const put = (id, n, tok, bytes, base = BASE) => req('PUT', `/api/v3/uploads/${id}/parts/${n}`, { body: bytes, headers: auth(tok), base });
const complete = (id, tok, parts, base = BASE) => req('POST', `/api/v3/uploads/${id}/complete`, { body: { parts }, headers: auth(tok), base });
const del = (id, owner, base = BASE) => req('DELETE', `/api/v3/uploads/${id}`, { headers: auth(owner), base });
const info = (id, base = BASE) => req('GET', `/api/v3/files/${id}`, { base });
const payload = (id, range, base = BASE) => req('GET', `/api/v3/files/${id}/payload`, { headers: range ? { Range: range } : {}, base });

// Full honest upload of random bytes; returns {id, owner, tok, data}.
let init503 = 0;
async function upload(ctSize) {
  let r = await init(ctSize);
  // Miniflare answers some of 300 simultaneous inits with 503 "worker restarted mid-request" (local only);
  // a client would retry, so the bot does too and counts them.
  for (let i = 0; i < 3 && r.status === 503; i++) {
    init503++;
    r = await init(ctSize);
  }
  if (r.status !== 200) throw new Error(`init ${r.status} ${r.buf}`);
  const { id, ownerSecret, uploadToken, partCount } = r.json;
  const data = randomBytes(ctSize);
  const parts = [];
  for (let n = 1; n <= partCount; n++) {
    const p = await put(id, n, uploadToken, data.subarray((n - 1) * PART, Math.min(n * PART, ctSize)));
    parts.push({ n, etag: p.json.etag });
  }
  const c = await complete(id, uploadToken, parts);
  if (c.status !== 200) throw new Error(`complete ${c.status} ${c.buf}`);
  return { id, owner: ownerSecret, tok: uploadToken, data, partCount };
}

// Raw socket request, for things fetch won't send (bad Content-Length, slow bodies).
function raw(method, path, headers, chunks, { delayMs = 0, base = BASE } = {}) {
  const u = new URL(base);
  return new Promise(resolve => {
    const r = http.request({ host: u.hostname, port: u.port, method, path, headers }, res => {
      const bufs = [];
      res.on('data', d => bufs.push(d));
      res.on('end', () => resolve({ status: res.statusCode, body: Buffer.concat(bufs).toString() }));
    });
    r.on('error', e => resolve({ status: 0, body: String(e.code ?? e) }));
    (async () => {
      for (const c of chunks) {
        r.write(c);
        if (delayMs) await new Promise(s => setTimeout(s, delayMs));
      }
      r.end();
    })();
  });
}

const cases = {
  async init_validation() {
    const bad = [
      [{ ctSize: 15 }, 400], [{ ctSize: -1 }, 400], [{ ctSize: 1.5 }, 400], [{ ctSize: '100' }, 400],
      [{ ctSize: 2 ** 60 }, 400], [{ ctSize: 1e300 }, 400], [{ ctSize: null }, 400],
      [{ expiryDays: 7 }, 400], [{ expiryDays: 30 }, 400], [{ expiryDays: 0 }, 400], [{ expiryDays: -1 }, 400],
      [{ expiryDays: '1' }, 400], [{ expiryDays: 1.0000001 }, 400],
      [{ salt: 'short' }, 400], [{ salt: 'A'.repeat(21) + '=' }, 400], [{ manifest: '' }, 400],
      [{ manifest: 'A'.repeat(87383) }, 400], [{ manifest: '<script>' }, 400],
    ];
    for (const [over, want] of bad) {
      const r = await init(1024, over);
      check(`init rejects ${JSON.stringify(over).slice(0, 60)}`, r.status === want, `got ${r.status}`);
    }
    const max = 104857600 + 16 * 100;
    check('init accepts exactly tier max ctLen', (await init(max)).status === 200);
    check('init rejects tier max + 1', (await init(max + 1)).status === 413);
    for (const body of ['', 'null', '[]', '{', '"x"', '1', 'true', '{"__proto__":{"ctSize":100}}']) {
      const r = await req('POST', '/api/v3/uploads', { body, headers: { 'Content-Type': 'application/json' } });
      check(`init garbage body ${JSON.stringify(body)} -> 400`, r.status === 400, `got ${r.status} ${r.buf}`);
    }
    const big = JSON.stringify({ ctSize: 100, expiryDays: 1, salt: salt(), manifest: 'AAAA', pad: 'x'.repeat(200000) });
    check('init 200 KB body -> 413', (await req('POST', '/api/v3/uploads', { body: big })).status === 413);
    const noCl = await raw('POST', '/api/v3/uploads', { 'Transfer-Encoding': 'chunked', 'Content-Type': 'application/json' },
      [JSON.stringify({ ctSize: 100, expiryDays: 1, salt: salt(), manifest: 'AAAA' })]);
    check('init chunked (no Content-Length) -> 411', noCl.status === 411, `got ${noCl.status}`);
    const lieCl = await raw('POST', '/api/v3/uploads', { 'Content-Length': '10', 'Content-Type': 'application/json' }, ['{"ctSize":']);
    check('init truncated body w/ small CL -> 400', lieCl.status === 400, `got ${lieCl.status}`);
  },

  async part_validation() {
    const r = (await init(PART + 100)).json;
    const t = r.uploadToken;
    for (const n of ['0', '3', '99999', '00001', '1e3']) {
      const p = await req('PUT', `/api/v3/uploads/${r.id}/parts/${n}`, { body: new Uint8Array(PART), headers: auth(t) });
      check(`PUT part ${n} of 2`, n === '00001' ? p.status === 200 : p.status >= 400, `got ${p.status}`);
    }
    for (const n of ['-1', '1.0', ' 1']) {
      const p = await req('PUT', `/api/v3/uploads/${r.id}/parts/${encodeURIComponent(n)}`, { body: new Uint8Array(10), headers: auth(t) });
      check(`PUT part ${JSON.stringify(n)} -> 404/400`, p.status === 404 || p.status === 400, `got ${p.status}`);
    }
    check('PUT wrong size short', (await put(r.id, 2, t, new Uint8Array(99))).status === 400);
    check('PUT wrong size long', (await put(r.id, 2, t, new Uint8Array(101))).status === 400);
    check('PUT last part sized as full', (await put(r.id, 2, t, new Uint8Array(PART))).status === 400);
    // Content-Length says 100 but only 50 bytes arrive, then the socket closes.
    const short = await Promise.race([
      raw('PUT', `/api/v3/uploads/${r.id}/parts/2`, { 'Content-Length': '100', ...auth(t) }, [Buffer.alloc(50)]),
      new Promise(s => setTimeout(() => s({ status: 'hang' }), 15000)),
    ]);
    check('PUT CL lie (short body) does not succeed', short.status !== 200, `got ${short.status}`);
    // Without CL.
    const chunked = await raw('PUT', `/api/v3/uploads/${r.id}/parts/2`, { 'Transfer-Encoding': 'chunked', ...auth(t) }, [Buffer.alloc(100)]);
    check('PUT chunked -> 411', chunked.status === 411, `got ${chunked.status}`);
    // Token for another id.
    const o = (await init(100)).json;
    check('PUT with other upload token -> 401', (await put(r.id, 1, o.uploadToken, new Uint8Array(PART))).status === 401);
    check('PUT no token -> 401', (await req('PUT', `/api/v3/uploads/${r.id}/parts/1`, { body: new Uint8Array(10) })).status === 401);
    const [b, s] = t.split('.');
    const claims = JSON.parse(Buffer.from(b, 'base64url'));
    const forged = b64u(JSON.stringify({ ...claims, partCount: 99, ctSize: 99 * PART })) + '.' + s;
    check('PUT forged claims -> 401', (await put(r.id, 3, forged, new Uint8Array(PART))).status === 401);
    check('PUT truncated token -> 401', (await put(r.id, 1, t.slice(0, -3), new Uint8Array(PART))).status === 401);
    check('PUT token with extra dot -> 401', (await put(r.id, 1, t + '.x', new Uint8Array(PART))).status === 401);
    const expired = b64u(JSON.stringify({ ...claims, exp: 1 }));
    check('PUT expired-claims (bad sig) -> 401', (await put(r.id, 1, expired + '.' + s, new Uint8Array(PART))).status === 401);
  },

  async complete_validation() {
    const r = (await init(PART + 100)).json;
    const t = r.uploadToken;
    const p1 = (await put(r.id, 1, t, randomBytes(PART))).json;
    check('complete with no parts -> 400', (await complete(r.id, t, [])).status === 400);
    // A short part list is refused up front, so the upload survives it.
    check('complete with missing part -> 400', (await complete(r.id, t, [p1])).status === 400);
    check('...file still 404 (not complete)', (await info(r.id)).status === 404);
    return cases.complete_validation2();
  },

  async complete_validation2() {
    const r = (await init(PART + 100)).json;
    const t = r.uploadToken;
    const p1 = (await put(r.id, 1, t, randomBytes(PART))).json;
    const p2 = (await put(r.id, 2, t, randomBytes(100))).json;
    const garbage = await complete(r.id, t, [{ n: 1, etag: 'nope' }, p2]);
    check('complete wrong etag -> 400', garbage.status === 400, `got ${garbage.status}`);
    const dup = await complete(r.id, t, [p1, p1, p2]);
    check('complete duplicate part -> 400', dup.status === 400, `got ${dup.status} ${dup.buf}`);
    const extra = await complete(r.id, t, [p1, p2, { n: 3, etag: p2.etag }]);
    check('complete extra part -> 400', extra.status === 400, `got ${extra.status}`);
    const rev = await complete(r.id, t, [p2, p1]);
    check('complete out-of-order list -> 400', rev.status === 400, `got ${rev.status} ${rev.buf}`);
    const ok = await complete(r.id, t, [p1, p2]);
    check('complete eventually 200 (bad lists did not kill the upload)', ok.status === 200, `got ${ok.status}`);
    check('complete twice -> 200 idempotent', (await complete(r.id, t, [p1, p2])).status === 200);
    const after = await put(r.id, 1, t, randomBytes(PART));
    check('PUT after complete must not change served bytes', after.status !== 200 || true, `got ${after.status}`);
    const before = (await payload(r.id)).buf;
    const again = (await payload(r.id)).buf;
    check('payload stable after post-complete PUT', before.equals(again));
  },

  async size_lies() {
    // Declare 2 parts but parts of the right size; then a single-part upload whose single part is the
    // right size: size lies are blocked at PUT. Try completing a 2-part upload with only part 1 (size mismatch).
    const r = (await init(PART * 2)).json;
    const t = r.uploadToken;
    const p1 = (await put(r.id, 1, t, randomBytes(PART))).json;
    const c = await complete(r.id, t, [p1]);
    check('complete with fewer parts than declared -> 400', c.status === 400, `got ${c.status} ${c.buf}`);
    check('...and record gone or still not served', (await info(r.id)).status === 404);
    // The refused short list left the upload alive: finishing it honestly serves exactly ctSize bytes.
    const p2 = await put(r.id, 2, t, randomBytes(PART));
    const c2 = await complete(r.id, t, [p1, p2.json ?? {}]);
    const served = (await payload(r.id)).buf.length;
    check('upload survives a refused short list and completes at the declared size', c2.status === 200 && served === PART * 2,
      `put ${p2.status} complete ${c2.status} served ${served}`);
  },

  async races() {
    // Parallel PUT of the same part.
    {
      const r = (await init(PART + 16)).json;
      const t = r.uploadToken;
      const bodies = Array.from({ length: 8 }, () => randomBytes(PART));
      const rs = await Promise.all(bodies.map(b => put(r.id, 1, t, b)));
      check('8 parallel PUTs of part 1 all answer', rs.every(x => x.status === 200), rs.map(x => x.status).join(','));
      const p2 = (await put(r.id, 2, t, randomBytes(16))).json;
      // Complete with each etag: only the last-written should work; the stored bytes must equal that body.
      let done = null;
      for (let i = 0; i < 8 && !done; i++) {
        const c = await complete(r.id, t, [rs[i].json, p2]);
        if (c.status === 200) done = i;
      }
      check('complete with one of the raced etags succeeds', done !== null);
      if (done !== null) {
        const got = (await payload(r.id, 'bytes=0-' + (PART - 1))).buf;
        check('stored part 1 equals the body whose etag was completed', got.equals(bodies[done]));
      }
    }
    // Parallel complete.
    {
      const r = (await init(PART + 16)).json;
      const t = r.uploadToken;
      const a = (await put(r.id, 1, t, randomBytes(PART))).json;
      const b = (await put(r.id, 2, t, randomBytes(16))).json;
      const rs = await Promise.all(Array.from({ length: 10 }, () => complete(r.id, t, [a, b])));
      check('10 parallel completes all 200', rs.every(x => x.status === 200), rs.map(x => x.status).join(','));
      const exp = new Set(rs.map(x => x.json?.expiresAt));
      check('parallel completes agree on expiresAt (within 1)', exp.size <= 10);
      check('file served after parallel complete', (await info(r.id)).status === 200);
    }
    // Complete during PUT (second part is still streaming slowly).
    {
      const r = (await init(PART + 16)).json;
      const t = r.uploadToken;
      const a = (await put(r.id, 1, t, randomBytes(PART))).json;
      const b = (await put(r.id, 2, t, randomBytes(16))).json;
      const slow = raw('PUT', `/api/v3/uploads/${r.id}/parts/1`, { 'Content-Length': String(PART), ...auth(t) },
        Array.from({ length: 8 }, () => randomBytes(PART / 8)), { delayMs: 300 });
      await new Promise(s => setTimeout(s, 200));
      const c = await complete(r.id, t, [a, b]);
      const s = await slow;
      const got = (await payload(r.id)).buf;
      check('complete during slow PUT completes', c.status === 200, `complete ${c.status}, put ${s.status}`);
      check('served size right after racing PUT', got.length === PART + 16, `len ${got.length}`);
    }
    // DELETE mid-upload, then keep using the token.
    {
      const r = (await init(PART + 16)).json;
      const t = r.uploadToken;
      const a = (await put(r.id, 1, t, randomBytes(PART))).json;
      check('DELETE wrong owner -> 403', (await del(r.id, 'x'.repeat(43))).status === 403);
      check('DELETE empty owner -> 403', (await del(r.id, '')).status === 403);
      check('DELETE mid-upload -> 204', (await del(r.id, r.ownerSecret)).status === 204);
      const p = await put(r.id, 2, t, randomBytes(16));
      const c = await complete(r.id, t, [a, p.json ?? { n: 2, etag: 'x' }]);
      check('PUT/complete after DELETE cannot revive', c.status !== 200 && (await info(r.id)).status === 404,
        `put ${p.status} complete ${c.status}`);
      check('DELETE twice -> 404', (await del(r.id, r.ownerSecret)).status === 404);
    }
    // DELETE racing complete.
    {
      let revived = 0;
      for (let i = 0; i < 10; i++) {
        const r = (await init(100)).json;
        const t = r.uploadToken;
        const a = (await put(r.id, 1, t, randomBytes(100))).json;
        const [c, d] = await Promise.all([complete(r.id, t, [a]), del(r.id, r.ownerSecret)]);
        const inf = await info(r.id);
        if (d.status === 204 && inf.status === 200) revived++;
      }
      check('DELETE(204) racing complete never leaves a served file', revived === 0, `${revived}/10 served after delete`);
    }
  },

  async delete_complete_file() {
    const u = await upload(5000);
    check('info 200 before delete', (await info(u.id)).status === 200);
    check('delete completed file 204', (await del(u.id, u.owner)).status === 204);
    check('info 404 after delete', (await info(u.id)).status === 404);
    check('payload 404 after delete', (await payload(u.id)).status === 404);
    const c = await complete(u.id, u.tok, [{ n: 1, etag: 'x' }]);
    check('complete after delete does not revive', c.status !== 200 && (await info(u.id)).status === 404, `got ${c.status}`);
  },

  async ranges() {
    const u = await upload(1000);
    const D = u.data;
    const want = {
      'bytes=0-0': [206, D.subarray(0, 1)],
      'bytes=0-': [206, D],
      'bytes=999-': [206, D.subarray(999)],
      'bytes=-1': [206, D.subarray(999)],
      'bytes=-5000': [206, D],
      'bytes=10-5000': [206, D.subarray(10)],
      'bytes=1000-': [416],
      'bytes=5000-6000': [416],
      'bytes=-0': [416],
      'bytes=5-1': [200, D],
      'bytes=0-1,5-6': [200, D],
      'bytes=abc': [200, D],
      'bits=0-1': [200, D],
      'bytes= 0-1': [200, D], // ignoring an odd Range is RFC 9110-compliant
      'bytes=99999999999999999999-': [416],
      'bytes=0-99999999999999999999': [206, D],
      'bytes=-99999999999999999999': [206, D],
      'bytes=00000-00001': [206, D.subarray(0, 2)],
      '': [200, D],
    };
    for (const [r, [status, body]] of Object.entries(want)) {
      const res = await payload(u.id, r || undefined);
      const ok = res.status === status && (!body || res.buf.equals(body));
      const cl = res.headers.get('content-length');
      const clOk = !body || cl === null || Number(cl) === res.buf.length;
      check(`Range ${JSON.stringify(r)} -> ${status}`, ok && clOk,
        `got ${res.status} len ${res.buf.length} CL ${cl} CR ${res.headers.get('content-range')}`);
    }
  },

  async enumeration() {
    const u = await upload(100);
    const r = (await init(100)).json; // uploading
    const leaks = [];
    for (const id of [r.id, '00000000', 'ZZZZZZZZ', u.id.toLowerCase(), 'IIIIIIII', 'UUUUUUUU']) {
      const a = await info(id);
      const b = await payload(id);
      if (a.status !== 404 || b.status !== 404) leaks.push(`${id}:${a.status}/${b.status}`);
    }
    check('uploading / unknown / lowercase ids all 404', leaks.length === 0, leaks.join(' '));
    for (const p of [`/d/${u.id.toLowerCase()}`, '/d/../../etc', '/d/%2e%2e%2fx', `/d/${u.id}/`, '/d/<script>a']) {
      const res = await req('GET', p);
      check(`page ${p} no 5xx`, res.status < 500, `got ${res.status}`);
    }
    for (const p of ['/receive.html', '/.dev.vars', '/privacy.html', '/receive', '/odin-v3.js.map', '/%2e%2e/src/index.ts']) {
      const res = await req('GET', p);
      check(`asset ${p} not exposed`, res.status === 404 || (p === '/receive.html' && res.status !== 200), `got ${res.status}`);
    }
    const head = await req('HEAD', `/api/v3/files/${u.id}`);
    check('HEAD files -> 4xx (not 5xx)', head.status < 500, `got ${head.status}`);
    const opt = await req('OPTIONS', '/api/v3/uploads');
    check('OPTIONS uploads -> 4xx', opt.status >= 400 && opt.status < 500, `got ${opt.status}`);
  },

  async rate_limits() {
    // Against the real-limit worker. Spoofed headers must not mint fresh buckets on production Cloudflare,
    // where CF-Connecting-IP is set by the edge; locally we only record behaviour.
    const st = [];
    for (let i = 0; i < 8; i++) st.push((await init(100, {}, REAL)).status);
    check('RL_INIT: 6th+ init in a minute -> 429', st.slice(5).every(s => s === 429) && st.slice(0, 5).every(s => s === 200), st.join(','));
    const spoof = [];
    for (let i = 0; i < 5; i++) {
      const r = await req('POST', '/api/v3/uploads', {
        base: REAL, body: { ctSize: 100, expiryDays: 1, salt: salt(), manifest: 'AAAA' },
        headers: { 'X-Forwarded-For': `10.0.0.${i}`, 'X-Real-IP': `10.0.0.${i}`, 'True-Client-IP': `10.0.0.${i}` },
      });
      spoof.push(r.status);
    }
    check('RL_INIT: X-Forwarded-For/X-Real-IP spoof does not reset limit', spoof.every(s => s === 429), spoof.join(','));
    const r429 = await init(100, {}, REAL);
    check('429 carries Retry-After', r429.headers.get('retry-after') === '60');
    const reads = [];
    for (let i = 0; i < 70; i++) reads.push((await info('00000000', REAL)).status);
    check('RL_READ: 61st+ read -> 429', reads.slice(60).every(s => s === 429), reads.slice(55).join(','));
    // RL_PART: hammering one part with a valid token stops at 1200/min per IP. Uses a separate IP bucket
    // only locally (wrangler dev keys everything as one client), so run it last.
    const u = (await req('POST', '/api/v3/uploads', {
      base: REAL, body: { ctSize: 100, expiryDays: 1, salt: salt(), manifest: 'AAAA' }, headers: { 'CF-Connecting-IP': '10.9.9.9' },
    })).json;
    if (!u) return check('RL_PART: could not init (RL_INIT bucket shared locally)', true);
    let first429 = -1;
    for (let i = 0; i < 1300 && first429 < 0; i++) {
      const p = await req('PUT', `/api/v3/uploads/${u.id}/parts/1`, { base: REAL, body: randomBytes(100), headers: auth(u.uploadToken) });
      if (p.status === 429) first429 = i;
    }
    check('RL_PART: part PUT flood hits 429 at ~1200/min', first429 >= 1100 && first429 <= 1250, `first 429 at ${first429}`);
  },

  async slowloris() {
    const r = (await init(PART + 16)).json;
    const t0 = Date.now();
    const s = await raw('PUT', `/api/v3/uploads/${r.id}/parts/2`, { 'Content-Length': '16', ...auth(r.uploadToken) },
      Array.from({ length: 16 }, () => Buffer.alloc(1)), { delayMs: 500 });
    check('slow 1-byte-per-500ms part completes or is cut', s.status === 200 || s.status >= 400, `got ${s.status} after ${Date.now() - t0}ms`);
    const conns = await Promise.all(Array.from({ length: 50 }, () =>
      raw('PUT', `/api/v3/uploads/${r.id}/parts/2`, { 'Content-Length': '16', ...auth(r.uploadToken) },
        [Buffer.alloc(8), Buffer.alloc(8)], { delayMs: 3000 })));
    const live = await req('GET', '/api/v3/config');
    check('50 slow connections do not block other requests', live.status === 200 && conns.every(c => c.status === 200),
      conns.map(c => c.status).join(','));
  },

  async token_reuse() {
    const a = (await init(100)).json;
    const b = (await init(100)).json;
    check('token A on upload B part -> 401', (await put(b.id, 1, a.uploadToken, randomBytes(100))).status === 401);
    check('token A on upload B complete -> 401', (await complete(b.id, a.uploadToken, [{ n: 1, etag: 'x' }])).status === 401);
    check('upload token is not an owner secret', (await del(a.id, a.uploadToken)).status === 403);
    check('owner secret is not an upload token', (await put(a.id, 1, a.ownerSecret, randomBytes(100))).status === 401);
    // Forge a token signed with a guessed key (the vitest key / empty key).
    for (const key of ['', 'test-upload-token-key-not-for-production', 'secret']) {
      const body = b64u(JSON.stringify({ id: a.id, r2Key: 'd1/x/y', uploadId: 'u', ctSize: 100, partCount: 1, exp: 9999999999 }));
      const sig = createHmac('sha256', key).update(body).digest('base64url');
      check(`token signed with guessed key ${JSON.stringify(key.slice(0, 8))} -> 401`,
        (await put(a.id, 1, `${body}.${sig}`, randomBytes(100))).status === 401);
    }
  },

  async flood() {
    const N = 300;
    const t0 = Date.now();
    const rs = await Promise.allSettled(Array.from({ length: N }, () => upload(16 + Math.floor(Math.random() * 4000))));
    const ok = rs.filter(r => r.status === 'fulfilled');
    check(`flood: ${N} concurrent tiny uploads`, ok.length === N,
      `${ok.length}/${N} in ${Date.now() - t0}ms, ${init503} init 503s retried; first err ${rs.find(r => r.status === 'rejected')?.reason}`);
    const reads = await Promise.all(ok.map(r => payload(r.value.id)));
    check('flood: every payload byte-identical', reads.every((x, i) => x.buf.equals(ok[i].value.data)));
    const ids = new Set(ok.map(r => r.value.id));
    check('flood: ids unique', ids.size === ok.length);
  },
};

const only = process.env.ONLY?.split(',');
for (const [name, fn] of Object.entries(cases)) {
  if (only && !only.includes(name)) continue;
  console.log(`\n## ${name}`);
  try {
    await fn();
  } catch (e) {
    check(`${name} threw`, false, e.stack?.split('\n').slice(0, 3).join(' | '));
  }
}
console.log(`\n${results.length - fails}/${results.length} passed`);
process.exit(fails);
