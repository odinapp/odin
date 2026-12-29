import { beforeAll, describe, expect, it } from 'vitest';
import { env, SELF } from 'cloudflare:test';
import vectors from '../../../packages/odin_core/test/vectors/v3.json';
import {
  CHUNK_CT,
  MANIFEST_CT_MAX,
  PART_SIZE,
  ctLen,
  decryptStream,
  deriveKeys,
  newWords,
  openManifest,
  parseShareCode,
  partCountFor,
  sealManifest,
  sealPart,
} from '../../public/odin-v3.js';
import { fromB64url, validateFileMeta } from '../../public/receive.js';
import { WORDS } from '../../public/words.js';
import {
  BROWSER_MAX,
  MAX_FILES,
  crc32,
  endText,
  fileKinds,
  filePick,
  folderPicks,
  liveLinks,
  prepare as preparePicks,
  readFolder,
  sendError,
  sendSize as picksSize,
  shareEntries,
  tooBig,
  uploadShare,
  wordsMessage,
} from '../../public/send.js';
import { receivePath } from '../../public/home.js';

const BASE = 'https://odin.test';
const hex = (b: Uint8Array) => [...b].map((x) => x.toString(16).padStart(2, '0')).join('');
const unhex = (s: string) => new Uint8Array(s.match(/../g)!.map((h) => parseInt(h, 16)));
const sha256 = async (b: BufferSource) => hex(new Uint8Array(await crypto.subtle.digest('SHA-256', b)));
const bytes = (n: number) => Uint8Array.from({ length: n }, (_, j) => j % 251);
const file = (name: string, content: string | Uint8Array, lastModified = Date.UTC(2026, 11, 23, 10, 20, 30)) =>
  new File([content], name, { lastModified });

const prepare = (files: File[], signal?: AbortSignal) => preparePicks(files.map(filePick), signal);
const sendSize = (files: File[]) => picksSize(files.map(filePick));
const uniqueNames = (names: string[]) => shareEntries(names.map((n) => filePick(file(n, '')))).map((e: { path: string }) => e.path);

/** A file as a folder input gives it. */
const inFolder = (path: string, content: string) =>
  Object.defineProperty(file(path.split('/').at(-1)!, content), 'webkitRelativePath', { value: path });

type Tree = { [name: string]: string | Tree };
/** A dropped folder as browsers give it: entries come in batches, and an empty batch ends the list. */
function droppedFolder(name: string, tree: Tree, batch = 2): any {
  return {
    name,
    isDirectory: true,
    createReader() {
      const left = Object.entries(tree).map(([n, v]) =>
        typeof v === 'string' ? { name: n, isDirectory: false, file: (ok: (f: File) => void) => ok(file(n, v)) } : droppedFolder(n, v, batch),
      );
      return { readEntries: (ok: (e: unknown[]) => void) => ok(left.splice(0, batch)) };
    },
  };
}

type Req = { method: string; url: string; headers?: Record<string, string>; body?: BodyInit; signal?: AbortSignal; onProgress?: (n: number) => void };
type Res = { status: number; json: any; retryAfter: number };

let ip = 0;
/** The page's request function, over the real worker. Each uploader gets its own address, so rate limits don't mix. */
function client(intercept: (r: Req, go: () => Promise<Res>) => Promise<Res> = (_, go) => go()) {
  const address = `10.9.0.${++ip}`;
  const log: string[] = [];
  const request = (r: Req) =>
    intercept(r, async () => {
      r.signal?.throwIfAborted();
      log.push(`${r.method} ${r.url.replace(/[0-9A-Z]{16}/, 'ID')}`);
      const res = await SELF.fetch(BASE + r.url, {
        method: r.method,
        headers: {
          ...r.headers,
          'CF-Connecting-IP': address,
          ...(r.body ? { 'Content-Length': String(typeof r.body === 'string' ? r.body.length : (r.body as Uint8Array).length) } : {}),
        },
        body: r.body,
      });
      const text = await res.text();
      return { status: res.status, json: text ? JSON.parse(text) : null, retryAfter: Number(res.headers.get('Retry-After')) || 0 };
    });
  return { request, log };
}
const sleep = async () => {};

/** Opens a share the way the receive page does. */
async function receive(id: string, words: string) {
  const info: any = await (await SELF.fetch(`${BASE}/api/v3/files/${id}`)).json();
  const keys = await deriveKeys(words, fromB64url(info.salt));
  const manifest: any = await openManifest(keys, fromB64url(info.manifest));
  validateFileMeta(info, manifest);
  const res = await SELF.fetch(`${BASE}/api/v3/files/${id}/payload`);
  const plain = await new Response(
    res.body!.pipeThrough(decryptStream(keys, { ctSize: info.ctSize, plainSize: manifest.size })),
  ).arrayBuffer();
  return { info, manifest, plain: new Uint8Array(plain) };
}

beforeAll(() => {
  // workerd can't compile Argon2's WebAssembly; words_vectors.node.mjs checks the real one.
  (globalThis as any).hashwasm = {
    argon2id: async ({ password }: { password: string }) =>
      new Uint8Array(await crypto.subtle.digest('SHA-256', new TextEncoder().encode(password))),
  };
});

describe('sealing', { timeout: 30000 }, () => {
  it('seals every payload vector to the recorded bytes, part by part', async () => {
    const keys = await deriveKeys(vectors.secret, unhex(vectors.salt));
    for (const v of vectors.payloads) {
      const source = new Blob([bytes(v.size)]);
      expect(partCountFor(v.ctLen)).toBe(v.partCount);
      const parts = [];
      for (let n = 1; n <= v.partCount; n++) parts.push(await sealPart(keys, source, n));
      parts.slice(0, -1).forEach((p) => expect(p.length).toBe(PART_SIZE));
      expect(await sha256(await new Blob(parts).arrayBuffer()), `size ${v.size}`).toBe(v.sha256);
      await expect(sealPart(keys, source, v.partCount + 1)).rejects.toThrow(RangeError);
      await expect(sealPart(keys, source, 0)).rejects.toThrow(RangeError);
    }
  });

  it('refuses a file that got shorter', async () => {
    const keys = await deriveKeys(vectors.secret, unhex(vectors.salt));
    const shrunk = { size: 100, slice: () => new Blob([bytes(60)]) };
    await expect(sealPart(keys, shrunk as any, 1)).rejects.toThrow('The file changed.');
  });

  it('seals the manifest vector, and drops files from the end of one that is too long', async () => {
    const keys = await deriveKeys(vectors.secret, unhex(vectors.salt));
    expect(hex(await sealManifest(keys, JSON.parse(vectors.manifest.json)))).toBe(vectors.manifest.sealed);

    const files = Array.from({ length: 5000 }, (_, i) => ({ path: `fotografía ${i}.jpg`, size: i }));
    const sealed = await sealManifest(keys, { name: 'Odin files.zip', size: 1, zipped: true, fileCount: 5000, files });
    expect(sealed.length).toBeLessThanOrEqual(MANIFEST_CT_MAX);
    expect(sealed.length).toBeGreaterThan(MANIFEST_CT_MAX - 60);
    const opened: any = await openManifest(keys, sealed);
    expect(opened.fileCount).toBe(5000);
    expect(opened.files).toEqual(files.slice(0, opened.files.length));
    await expect(sealManifest(keys, { name: 'x'.repeat(70000), files: [] })).rejects.toThrow('too long');
  });

  it('makes 5 known words, different every time', () => {
    const made = Array.from({ length: 200 }, newWords);
    for (const w of made) {
      expect(w.split('-')).toHaveLength(5);
      expect(w.split('-').every((x) => WORDS.includes(x))).toBe(true);
    }
    expect(new Set(made).size).toBe(200);
    expect(new Set(made.flatMap((w) => w.split('-'))).size).toBeGreaterThan(500);
  });
});

describe('preparing files', () => {
  it('names repeats like the app', () => {
    expect(uniqueNames(['a.txt', 'a.txt', 'a (1).txt', '.env', '.env', 'b', 'b', 'x.tar.gz', 'x.tar.gz'])).toEqual([
      'a.txt',
      'a (1).txt',
      'a (1) (1).txt',
      '.env',
      '.env (1)',
      'b',
      'b (1)',
      'x.tar.gz',
      'x.tar (1).gz',
    ]);
  });

  it('keeps a slash out of a name, so no receiver reads it as a folder', async () => {
    expect(uniqueNames(['trail\\', '..\\up.txt', 'C:\\x.txt', 'a/b', 'a_b'])).toEqual(['trail_', '.._up.txt', 'C:_x.txt', 'a_b', 'a_b (1)']);
    const files = [file('..\\up.txt', 'x'), file('ok.txt', 'y')];
    const { source, manifest } = await prepare(files);
    expect(manifest.files.map((f: any) => f.path)).toEqual(['.._up.txt', 'ok.txt']);
    expect(new TextDecoder().decode(await source.arrayBuffer())).not.toContain('\\');
    expect(source.size).toBe(sendSize(files));
    expect((await prepare([file('one\\file', 'x')])).manifest.name).toBe('one_file');
  });

  it('computes CRC-32, whole or in pieces', () => {
    const check = new TextEncoder().encode('123456789');
    expect(crc32(check)).toBe(0xcbf43926);
    expect(crc32(check.subarray(4), crc32(check.subarray(0, 4)))).toBe(0xcbf43926);
    expect(crc32(new Uint8Array(0))).toBe(0);
  });

  it('sends one file as it is', async () => {
    const f = file('a.txt', 'hello');
    const { source, manifest } = await prepare([f]);
    expect(source).toBe(f);
    expect(manifest).toEqual({ name: 'a.txt', size: 5, zipped: false, fileCount: 1, files: [{ path: 'a.txt', size: 5 }] });
    expect(sendSize([f])).toBe(5);
  });

  it('zips several files with correct headers, sizes and offsets', async () => {
    const files = [file('a.txt', 'hello'), file('año.txt', '123456789'), file('a.txt', '')];
    const { source, manifest } = await prepare(files);
    expect(manifest).toEqual({
      name: 'Odin files.zip',
      size: source.size,
      zipped: true,
      fileCount: 3,
      files: [
        { path: 'a.txt', size: 5 },
        { path: 'año.txt', size: 9 },
        { path: 'a (1).txt', size: 0 },
      ],
    });
    expect(source.size).toBe(sendSize(files));

    const zip = new Uint8Array(await source.arrayBuffer());
    const v = new DataView(zip.buffer);
    const end = zip.length - 22;
    expect(v.getUint32(end, true)).toBe(0x06054b50);
    expect(v.getUint16(end + 10, true)).toBe(3);
    let at = v.getUint32(end + 16, true);
    expect(at + v.getUint32(end + 12, true)).toBe(end);
    for (const [i, content] of ['hello', '123456789', ''].entries()) {
      const nameLen = v.getUint16(at + 28, true);
      const local = v.getUint32(at + 42, true);
      const name = new TextDecoder().decode(zip.subarray(at + 46, at + 46 + nameLen));
      expect(v.getUint32(at, true)).toBe(0x02014b50);
      expect(name).toBe(manifest.files[i].path);
      expect(v.getUint16(at + 8, true)).toBe(name.includes('ñ') ? 0x0800 : 0);
      expect(v.getUint32(local, true)).toBe(0x04034b50);
      // Both headers repeat the same 26 bytes, from "version needed" to "extra length".
      expect(hex(zip.subarray(local + 4, local + 30))).toBe(hex(zip.subarray(at + 6, at + 32)));
      expect(v.getUint16(at + 12, true)).toBe((10 << 11) | (20 << 5) | 15);
      expect(v.getUint16(at + 14, true)).toBe((46 << 9) | (12 << 5) | 23);
      expect(v.getUint32(at + 16, true)).toBe(crc32(new TextEncoder().encode(content)));
      expect(v.getUint32(at + 24, true)).toBe(content.length);
      const data = local + 30 + nameLen;
      expect(new TextDecoder().decode(zip.subarray(data, data + content.length))).toBe(content);
      at += 46 + nameLen;
    }
    expect(at).toBe(end);
  });

  it('stops zipping when cancelled', async () => {
    const c = new AbortController();
    c.abort();
    await expect(prepare([file('a', 'x'), file('b', 'y')], c.signal)).rejects.toThrow();
  });

  it('takes everything up to the free limit, and names Odin Pro above it', () => {
    const GB = 1024 ** 3;
    expect(tooBig(GB, GB)).toBeNull();
    expect(tooBig(GB + 1, GB)).toBe('Free sends up to 1 GB. Odin Pro in the app sends up to 5 GB.');
    expect(tooBig(60 * 1024 ** 2, 50 * 1024 ** 2)).toBe('Free sends up to 50 MB. Odin Pro in the app sends up to 5 GB.');
    expect(tooBig(BROWSER_MAX + 1, 5 * GB)).toBe('This page sends up to 1 GB. The free app can send these.');
    expect(tooBig(5, Infinity)).toBeNull();
  });
});

describe('folders', () => {
  const tree = { 'a.txt': 'one', 'b.txt': 'two', 'c.txt': 'three', day2: { 'a.txt': 'four', deep: { 'd.txt': 'five' } }, empty: {} };
  const paths = (picks: any) => shareEntries(picks).map((e: { path: string }) => e.path);

  it('sends a dropped folder as a zip with its name, and every file in it', async () => {
    const pick = await readFolder(droppedFolder('Trip', tree));
    const { source, manifest } = await preparePicks([pick]);
    expect(manifest).toMatchObject({ name: 'Trip.zip', zipped: true, fileCount: 5, size: source.size });
    expect(manifest.files).toEqual([
      { path: 'a.txt', size: 3 },
      { path: 'b.txt', size: 3 },
      { path: 'c.txt', size: 5 },
      { path: 'day2/a.txt', size: 4 },
      { path: 'day2/deep/d.txt', size: 4 },
    ]);
    expect(source.size).toBe(picksSize([pick]));
    const zip = new TextDecoder().decode(await source.arrayBuffer());
    expect(zip).toContain('day2/deep/d.txtfive');
  });

  it('reads the same folder the same way from the folder button', async () => {
    const files = [inFolder('Trip/a.txt', 'one'), inFolder('Trip/day2/a.txt', 'four')];
    const { manifest } = await preparePicks(folderPicks(files));
    expect(manifest.name).toBe('Trip.zip');
    expect(manifest.files.map((f: any) => f.path)).toEqual(['a.txt', 'day2/a.txt']);
  });

  it('gives plain files when the browser ignores the folder option', () => {
    expect(folderPicks([file('a.txt', 'x')])).toMatchObject([{ name: 'a.txt', folder: false }]);
  });

  it('zips a folder that holds one file', async () => {
    const { manifest } = await preparePicks([await readFolder(droppedFolder('One', { 'x.txt': 'x' }))]);
    expect(manifest).toMatchObject({ name: 'One.zip', zipped: true, fileCount: 1 });
  });

  it('keeps folder names apart when more is sent, and never puts a file where a folder is', async () => {
    const trip = () => readFolder(droppedFolder('Trip', { 'a.txt': '1' }));
    expect(paths([await trip(), await trip(), filePick(file('Trip', 'x')), filePick(file('a.txt', 'y'))])).toEqual([
      'Trip/a.txt',
      'Trip (1)/a.txt',
      'Trip (2)',
      'a.txt',
    ]);
    const dotted = () => readFolder(droppedFolder('v1.2', { 'a.txt': '1' }));
    expect(paths([await dotted(), await dotted()])).toEqual(['v1.2/a.txt', 'v1.2 (1)/a.txt']);
  });

  it('keeps a slash out of the names inside a folder', async () => {
    expect(paths([await readFolder(droppedFolder('x', { '..\\up.txt': '1' }))])).toEqual(['.._up.txt']);
  });

  it('stops reading a folder with far too many files', async () => {
    const many = Object.fromEntries(Array.from({ length: MAX_FILES + 500 }, (_, i) => [`${i}`, '']));
    expect((await readFolder(droppedFolder('big', many, 100))).files).toHaveLength(MAX_FILES + 1);
  });
});

describe('sharing a link', () => {
  const words = 'tiger-taco-squad-bunch-latch';
  const link = `https://odin.prismwalls.com/d/#${words}`;

  it('says where to type the copied words, and still opens when all of it is pasted', () => {
    const text = wordsMessage(words, 'odin.prismwalls.com', link);
    expect(text).toMatch(/^tiger taco squad bunch latch\n.*odin\.prismwalls\.com/);
    expect(parseShareCode(text)).toEqual({ id: null, secret: words });
    expect(receivePath(text)).toBe(`/d/#${words}`);
  });

  it('says when a link ends', () => {
    expect(endText('2026-12-30T14:47:00Z', 'UTC')).toMatch(/^Wednesday.* 2:47\sPM$/);
  });

  it('remembers only links that still work, and survives anything else in storage', () => {
    const now = Date.parse('2026-12-29T12:00:00Z');
    const live = { id: 'A', words, ownerSecret: 's', expiresAt: '2026-12-30T12:00:00Z', name: 'a.txt' };
    const ended = { ...live, id: 'B', expiresAt: '2026-12-29T11:59:59Z' };
    expect(liveLinks(JSON.stringify([live, ended, null, { id: 'C' }, { ...live, expiresAt: 'x' }]), now)).toEqual([live]);
    for (const raw of [null, '', '{', '{}', '5', 'null']) expect(liveLinks(raw, now)).toEqual([]);
  });
});

describe('uploadShare', { timeout: 60000 }, () => {
  it('sends a three-part file that opens again byte for byte, reports progress, and can be deleted', async () => {
    const content = bytes(2 * PART_SIZE + 12345);
    const { source, manifest } = await prepare([file('big.bin', content)]);
    const { request, log } = client();
    const progress: number[] = [];
    const share = await uploadShare({ source, manifest, request, sleep, onProgress: (n: number) => progress.push(n) });
    expect(log).toHaveLength(5);
    expect(progress.at(-1)).toBe(ctLen(content.length));
    const got = await receive(share.id, share.words);
    expect(got.manifest.name).toBe('big.bin');
    expect(got.info.expiresAt).toBe(share.expiresAt);
    expect(await sha256(got.plain)).toBe(await sha256(content));

    const del = await SELF.fetch(`${BASE}/api/v3/uploads/${share.id}`, {
      method: 'DELETE',
      headers: { Authorization: `Bearer ${share.ownerSecret}` },
    });
    expect(del.status).toBe(204);
  });

  it('sends an empty file', async () => {
    const prepared = await prepare([file('empty', '')]);
    const share = await uploadShare({ ...prepared, request: client().request, sleep });
    expect((await receive(share.id, share.words)).plain.length).toBe(0);
  });

  it('retries a dropped part with exactly the same bytes, reading the file once', async () => {
    let reads = 0;
    const blob = new Blob([bytes(CHUNK_CT)]);
    const source = { size: blob.size, slice: (a: number, b: number) => (reads++, blob.slice(a, b)) };
    const seen: Uint8Array[] = [];
    const { request } = client((r, go) => {
      if (r.method !== 'PUT') return go();
      seen.push(r.body as Uint8Array);
      if (seen.length === 1) return Promise.reject(new Error('network'));
      if (seen.length === 2) return Promise.resolve({ status: 503, json: { error: 'x' }, retryAfter: 2 });
      return go();
    });
    const { manifest } = await prepare([file('a', bytes(CHUNK_CT))]);
    const share = await uploadShare({ source: source as any, manifest, request, sleep });
    expect(seen).toHaveLength(3);
    expect(seen[1]).toBe(seen[0]);
    expect(seen[2]).toBe(seen[0]);
    expect(reads).toBe(1);
    expect(await sha256((await receive(share.id, share.words)).plain)).toBe(await sha256(bytes(CHUNK_CT)));
  });

  it('survives lost replies to the first and the last request', async () => {
    let lost = 0;
    const { request, log } = client(async (r, go) => {
      const res = await go();
      if (r.method === 'POST' && log.filter((l) => l === log.at(-1)).length === 1) {
        lost++;
        throw new Error('network');
      }
      return res;
    });
    const share = await uploadShare({ ...(await prepare([file('a', 'hi')])), request, sleep });
    expect(lost).toBe(2);
    expect(new TextDecoder().decode((await receive(share.id, share.words)).plain)).toBe('hi');
  });

  it('takes new words, and so a new key, when the words are in use', async () => {
    const ids: string[] = [];
    const salts: string[] = [];
    const { request } = client((r, go) => {
      if (r.url !== '/api/v3/uploads') return go();
      const body = JSON.parse(r.body as string);
      ids.push(body.id);
      salts.push(body.salt);
      return ids.length === 1 ? Promise.resolve({ status: 409, json: { error: 'id taken' }, retryAfter: 0 }) : go();
    });
    const share = await uploadShare({ ...(await prepare([file('a', 'hi')])), request, sleep });
    expect(new Set(ids).size).toBe(2);
    expect(new Set(salts).size).toBe(2);
    expect(share.id).toBe(ids[1]);
  });

  it('waits for its turn when the network has started too many uploads, then sends', async () => {
    let refused = 0;
    const turns: number[] = [];
    const slept: number[] = [];
    const { request } = client((r, go) =>
      r.url === '/api/v3/uploads' && refused < 7
        ? (refused++, Promise.resolve({ status: 429, json: { error: 'too many requests' }, retryAfter: 60 }))
        : go(),
    );
    const share = await uploadShare({
      ...(await prepare([file('a', 'hi')])),
      request,
      onTurn: (ms: number) => turns.push(ms),
      sleep: async (ms: number) => void slept.push(ms),
    });
    expect(turns).toEqual(Array(7).fill(60_000));
    expect(slept).toEqual(turns);
    expect(new TextDecoder().decode((await receive(share.id, share.words)).plain)).toBe('hi');
  });

  it('stops waiting for a turn that never comes, and at once when cancelled', async () => {
    let calls = 0;
    const request = async () => (calls++, { status: 429, json: { error: 'too many requests' }, retryAfter: 60 });
    const prepared = await prepare([file('a', 'hi')]);
    await expect(uploadShare({ ...prepared, request, sleep })).rejects.toMatchObject({ status: 429 });
    expect(calls).toBeGreaterThan(10);
    expect(calls).toBeLessThan(30);

    const c = new AbortController();
    const sending = uploadShare({ ...prepared, request, signal: c.signal, onTurn: () => setTimeout(() => c.abort(), 5) });
    await expect(sending).rejects.toMatchObject({ name: 'AbortError' });
  });

  it('carries on after a connection that was gone for minutes', async () => {
    let lost = 0;
    let waited = 0;
    const { request } = client((r, go) =>
      r.url.endsWith('/parts/2') && lost < 40 ? (lost++, Promise.reject(new Error('network'))) : go(),
    );
    const content = bytes(2 * PART_SIZE);
    const share = await uploadShare({
      ...(await prepare([file('a', content)])),
      request,
      sleep: async (ms: number) => void (waited += ms),
    });
    expect(waited).toBeGreaterThan(4 * 60_000);
    expect(await sha256((await receive(share.id, share.words)).plain)).toBe(await sha256(content));
  });

  it('gives up at once on the daily limit and on a refusal, without uploading anything', async () => {
    for (const [status, error, retryAfter] of [[429, 'daily_limit', 40000], [413, 'file too large for tier', 0]] as const) {
      let calls = 0;
      const { request } = client(async () => (calls++, { status, json: { error }, retryAfter }));
      const failed = await uploadShare({ ...(await prepare([file('a', 'hi')])), request, sleep }).catch((e: unknown) => e);
      expect(failed).toMatchObject({ status, code: error });
      expect(calls).toBe(1);
    }
  });

  it('stops the other parts and deletes the upload when one part fails for good', async () => {
    const { request, log } = client((r, go) =>
      r.url.endsWith('/parts/2') ? Promise.resolve({ status: 400, json: { error: 'no' }, retryAfter: 0 }) : go(),
    );
    let id = '';
    const spy = (r: Req) => ((id ||= /uploads\/([0-9A-Z]{16})/.exec(r.url)?.[1] ?? ''), request(r));
    const prepared = await prepare([file('a', bytes(6 * PART_SIZE))]);
    await expect(uploadShare({ ...prepared, request: spy, sleep })).rejects.toMatchObject({ status: 400 });
    await expect.poll(() => env.KV_METADATA.get(id)).toBeNull();
    expect(log).toContain('DELETE /api/v3/uploads/ID');
    expect(log.some((l) => l.endsWith('/complete'))).toBe(false);
  });

  it('deletes the upload when it is cancelled half way', async () => {
    const c = new AbortController();
    let id = '';
    const { request, log } = client(async (r, go) => {
      const res = await go();
      if (r.method === 'PUT') {
        id = /uploads\/([0-9A-Z]{16})/.exec(r.url)![1];
        c.abort();
      }
      return res;
    });
    const prepared = await prepare([file('a', bytes(3 * PART_SIZE))]);
    await expect(uploadShare({ ...prepared, signal: c.signal, request, sleep })).rejects.toThrow();
    await expect.poll(() => env.KV_METADATA.get(id)).toBeNull();
    expect(log.some((l) => l.endsWith('/complete'))).toBe(false);
  });

  it('stops trying after 6 lost connections', async () => {
    let calls = 0;
    const request = () => (calls++, Promise.reject(new Error('network')));
    await expect(uploadShare({ ...(await prepare([file('a', 'hi')])), request, sleep })).rejects.toMatchObject({ status: 0 });
    expect(calls).toBe(6);
  });
});

describe('sendError', () => {
  it('explains each failure in plain words', () => {
    expect(sendError({ status: 429, code: 'daily_limit' })).toMatch(/starts again tomorrow/);
    expect(sendError({ status: 429, code: 'too many requests' })).toMatch(/Wait a minute/);
    expect(sendError({ status: 413, code: '' })).toMatch(/too big/);
    expect(sendError({ status: 0, code: '' })).toMatch(/connection dropped/);
    expect(sendError({ status: 500, code: '' })).toMatch(/on our side/);
    expect(sendError(new DOMException('x', 'NotReadableError'))).toMatch(/changed or was moved/);
    expect(sendError(new Error('The file changed.'))).toMatch(/changed or was moved/);
    expect(sendError(new TypeError('boom'))).toMatch(/in this browser/);
  });
});

describe('the send card', () => {
  it('has every element that send.js looks up, and nothing the page policy would block', async () => {
    const html = await (await SELF.fetch(`${BASE}/`)).text();
    const js = await (await SELF.fetch(`${BASE}/send.js`)).text();
    const ids = new Set([...js.matchAll(/\$\('([a-z-]+)'\)/g)].map((m) => m[1]));
    expect(ids.size).toBeGreaterThan(20);
    for (const id of [...ids, 'send-pick', 'send-ready', 'send-sending', 'send-done']) {
      expect(html.match(new RegExp(`id="${id}"`, 'g')), id).toHaveLength(1);
    }
  });

  it('passes only MIME types (never file names) and non-zero active progress to the 3D scene', async () => {
    const picked = Array.from({ length: 12 }, (_, i) =>
      new File(['secret'], `private-${i}.pdf`, { type: i === 0 ? 'image/png' : 'application/pdf' }),
    );
    const kinds = fileKinds(picked);
    expect(kinds).toHaveLength(8);
    expect(kinds[0]).toEqual({ type: 'image/png' });
    for (const k of kinds) {
      expect(Object.keys(k)).toEqual(['type']);
      expect(k).not.toBeInstanceOf(File);
      expect(JSON.stringify(k)).not.toContain('private');
    }
    expect(fileKinds([{}])).toEqual([{ type: '' }]);

    const js = await (await SELF.fetch(`${BASE}/send.js`)).text();
    expect(js).toContain("tell('odin-files', fileKinds(list))");
    expect(js).not.toContain("tell('odin-files', list)");
    expect(js).toContain("tell('odin-progress', Math.max(0.01, done / total))");
  });

  it('serves every module the pages import', async () => {
    for (const path of ['/home.js', '/send.js', '/receive.js', '/odin-v3.js', '/format.js', '/save-worker.js']) {
      const res = await SELF.fetch(BASE + path);
      expect(res.status, path).toBe(200);
      for (const [, dep] of (await res.text()).matchAll(/from '\.(\/[a-z0-9-]+\.js)'/g)) {
        const got = await SELF.fetch(BASE + dep);
        expect(got.status, dep).toBe(200);
        await got.arrayBuffer();
      }
    }
  });
});
