import { beforeAll, describe, expect, it, vi } from 'vitest';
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
  cleanSenderText,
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

  it('never lets a zip entry escape the unpack folder or collide on unsafe segments', async () => {
    const picks = [
      ...folderPicks([inFolder('/Trip/../escape.txt', '1'), inFolder('Trip//./sub/a\0b.txt', '2')]),
      await readFolder(droppedFolder('C:', { 'x.txt': '3', '..': { 'y.txt': '4' } })),
      filePick(file('..', '5')),
      filePick(file('.', '6')),
      filePick(file('', '7')),
    ];
    const entries = shareEntries(picks);
    const outPaths = entries.map((e: { path: string }) => e.path);
    expect(new Set(outPaths).size).toBe(outPaths.length);
    for (const p of outPaths) {
      expect(p).not.toMatch(/^\/|\\|\0|^[A-Za-z]:\//);
      for (const seg of p.split('/')) {
        expect(seg).not.toBe('');
        expect(seg).not.toBe('.');
        expect(seg).not.toBe('..');
      }
    }
    const { source } = await preparePicks(picks);
    expect(source.size).toBe(picksSize(picks));
    const loneDotDot = await preparePicks([await readFolder(droppedFolder('..', { 'a.txt': '1' }))]);
    expect(loneDotDot.manifest.name).toBe('_.zip');
  });

  it('stops reading a folder with far too many files without reading extra batches', async () => {
    let batchesRead = 0;
    const many = Object.fromEntries(Array.from({ length: MAX_FILES + 5000 }, (_, i) => [`${i}`, '']));
    const root = droppedFolder('big', many, 100);
    const origCreate = root.createReader.bind(root);
    root.createReader = () => {
      const reader = origCreate();
      return {
        readEntries(ok: (e: unknown[]) => void) {
          batchesRead++;
          reader.readEntries(ok);
        },
      };
    };
    expect((await readFolder(root)).files).toHaveLength(MAX_FILES + 1);
    expect(batchesRead).toBe(101);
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
    const now = new Date(2026, 11, 29, 14, 47).getTime();
    const at = (day: number, hour: number, minute = 0) => endText(new Date(2026, 11, day, hour, minute).toISOString(), now);
    expect(at(29, 14, 47)).toBe('in 1 minute');
    expect(at(29, 15, 27)).toBe('in 40 minutes');
    expect(at(29, 15, 47)).toBe('in 1 hour');
    expect(at(29, 19, 47)).toBe('in 5 hours');
    expect(at(30, 1, 47)).toBe('in 11 hours'); // Tonight for most people, not "tomorrow".
    expect(at(30, 14, 46)).toBe('tomorrow');
    expect(at(31, 0, 5)).toBe('in 2 days');
    expect(at(36, 14, 46)).toBe('in 7 days');
  });

  it('remembers only links that still work, and survives anything else in storage', () => {
    const now = Date.parse('2026-12-29T12:00:00Z');
    const live = { id: 'A', words, ownerSecret: 's', expiresAt: '2026-12-30T12:00:00Z', name: 'a.txt' };
    const ended = { ...live, id: 'B', expiresAt: '2026-12-29T11:59:59Z' };
    const noOwner = { id: 'D', words, expiresAt: '2026-12-30T12:00:00Z', name: 'd.txt' };
    const numericExpiry = { ...live, id: 'E', expiresAt: 9999 };
    const emptyId = { ...live, id: '' };
    const dup = { ...live, name: 'dup.txt' };
    expect(
      liveLinks(JSON.stringify([live, dup, ended, noOwner, numericExpiry, emptyId, null, { id: 'C' }, { ...live, expiresAt: 'x' }]), now),
    ).toEqual([live]);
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
    const turns: number[] = [];
    const request = async () => (calls++, { status: 429, json: { error: 'too many requests' }, retryAfter: 60 });
    const prepared = await prepare([file('a', 'hi')]);
    await expect(uploadShare({ ...prepared, request, sleep, onTurn: (ms: number) => turns.push(ms) })).rejects.toMatchObject({ status: 429 });
    expect(turns).toHaveLength(10);
    expect(calls).toBe(11);

    let noHeaderCalls = 0;
    let noHeaderTurns = 0;
    await expect(
      uploadShare({
        ...prepared,
        request: async () => (noHeaderCalls++, { status: 429, json: { error: 'too many requests' }, retryAfter: 0 }),
        sleep,
        onTurn: () => void noHeaderTurns++,
      }),
    ).rejects.toMatchObject({ status: 429 });
    expect(noHeaderTurns).toBe(0);
    expect(noHeaderCalls).toBe(6);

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

  it('gives up at once on the daily limit (even near UTC midnight or without Retry-After) and on a refusal, cleaning up signal listeners', async () => {
    for (const [status, error, retryAfter] of [
      [429, 'daily_limit', 40000],
      [429, 'daily_limit', 30],
      [429, 'daily_limit', 0],
      [413, 'file too large for tier', 0],
    ] as const) {
      let calls = 0;
      let turns = 0;
      const c = new AbortController();
      const addSpy = vi.spyOn(c.signal, 'addEventListener');
      const removeSpy = vi.spyOn(c.signal, 'removeEventListener');
      const { request } = client(async () => (calls++, { status, json: { error }, retryAfter }));
      const failed = await uploadShare({
        ...(await prepare([file('a', 'hi')])),
        signal: c.signal,
        onTurn: () => void turns++,
        request,
        sleep,
      }).catch((e: unknown) => e);
      expect(failed).toMatchObject({ status, code: error });
      expect(calls).toBe(1);
      expect(turns).toBe(0);
      expect(addSpy).toHaveBeenCalledTimes(1);
      expect(removeSpy).toHaveBeenCalledTimes(1);
      expect(removeSpy.mock.calls[0][1]).toBe(addSpy.mock.calls[0][1]);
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

  it('sends once in the init body only when asked for, and seals from and note into the manifest', async () => {
    const initBodies: any[] = [];
    const { request } = client((r, go) => {
      if (r.url === '/api/v3/uploads') initBodies.push(JSON.parse(r.body as string));
      return go();
    });
    const normal = await prepare([file('normal.txt', 'hi')]);
    await uploadShare({ ...normal, request, sleep });
    expect('once' in initBodies[0]).toBe(false);

    const withNote = await prepare([file('note.txt', 'hi')]);
    const manifest = { ...withNote.manifest, from: 'Sam', note: 'Here are the photos' };
    const share = await uploadShare({ source: withNote.source, manifest, once: true, request, sleep });
    expect(initBodies[1].once).toBe(true);
    const got = await receive(share.id, share.words);
    expect(got.manifest.from).toBe('Sam');
    expect(got.manifest.note).toBe('Here are the photos');
  });
});

describe('sendError', () => {
  it('explains each failure in plain words', () => {
    expect(sendError({ status: 400, code: 'one-download links are not available' })).toMatch(/Untick/);
    expect(sendError({ status: 429, code: 'daily_limit' })).toMatch(/starts again tomorrow/);
    expect(sendError({ status: 429, code: 'too many requests' })).toMatch(/Wait a minute/);
    expect(sendError({ status: 413, code: '' })).toMatch(/too big/);
    expect(sendError({ status: 0, code: '' })).toMatch(/connection dropped/);
    expect(sendError({ status: 500, code: '' })).toMatch(/on our side/);
    expect(sendError(new DOMException('x', 'NotReadableError'))).toMatch(/changed or was moved/);
    expect(sendError(new Error('The file changed.'))).toMatch(/changed or was moved/);
    expect(sendError(new TypeError('boom'))).toMatch(/in this browser/);
  });

  it('cleanSenderText strips invisible/bidi chars, trims line ends and caps code points', () => {
    expect(cleanSenderText('  \u200b\u202e  ', 40)).toBeNull();
    expect(cleanSenderText('  Zoë\u202e\nX  ', 40)).toBe('ZoëX');
    expect(cleanSenderText('a  \r\nb\u200b  \nc', 300, true)).toBe('a\nb\nc');
    expect(Array.from(cleanSenderText('🦉'.repeat(60), 40)!)).toHaveLength(40);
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

describe('sender browser state', () => {
  const IDS = [
    'send', 'send-title', 'send-input', 'send-folder', 'send-pick', 'send-choose', 'send-choose-folder',
    'send-max', 'send-links', 'send-links-list', 'send-ready', 'send-list', 'send-total', 'send-more',
    'send-over', 'send-over-text', 'send-go', 'send-sending', 'send-bar', 'send-progress-text', 'send-cancel',
    'send-done', 'send-host', 'send-words', 'send-link', 'send-copy', 'send-copy-words', 'send-share',
    'send-seen', 'send-from', 'send-note', 'send-once', 'send-once-row',
    'send-qr', 'send-qr-path', 'send-scan-note', 'send-expiry', 'send-kept', 'send-forget', 'send-again',
    'send-delete', 'send-status',
  ];

  function makeEl(tag = 'div') {
    const listeners = new Map<string, ((ev: any) => void)[]>();
    const attrs = new Map<string, string>();
    const classes = new Set<string>();
    const el: any = {
      tagName: tag.toUpperCase(),
      hidden: false,
      disabled: false,
      textContent: '',
      value: '',
      className: '',
      files: [],
      children: [] as any[],
      attributes: attrs,
      focused: 0,
      classList: {
        toggle: (k: string, on?: boolean) => (on ?? !classes.has(k) ? classes.add(k) : classes.delete(k)),
        remove: (k: string) => classes.delete(k),
        contains: (k: string) => classes.has(k),
      },
      addEventListener: (t: string, fn: (ev: any) => void) => listeners.set(t, [...(listeners.get(t) ?? []), fn]),
      dispatchEvent: (ev: any) => {
        for (const fn of listeners.get(ev.type) ?? []) fn(ev);
      },
      click: () => el.dispatchEvent({ type: 'click', preventDefault() {} }),
      focus: () => el.focused++,
      select: () => {},
      scrollIntoView: () => {},
      setAttribute: (k: string, v: string) => attrs.set(k, v),
      getAttribute: (k: string) => attrs.get(k) ?? null,
      removeAttribute: (k: string) => attrs.delete(k),
      toggleAttribute: (k: string, on?: boolean) => (on ? attrs.set(k, '') : attrs.delete(k)),
      replaceChildren: (...nodes: any[]) => (el.children = nodes),
      append: (...nodes: any[]) => el.children.push(...nodes),
    };
    return el;
  }

  function makeStorage(opts: { throwOnSet?: boolean } = {}) {
    const map = new Map<string, string>();
    return {
      map,
      getItem: (k: string) => map.get(k) ?? null,
      setItem: (k: string, v: string) => {
        if (opts.throwOnSet) throw new Error('QuotaExceededError');
        map.set(k, String(v));
      },
      removeItem: (k: string) => void map.delete(k),
    };
  }

  async function mount(opts: { links?: any[]; shown?: string; throwOnSet?: boolean; confirm?: () => boolean; xhr?: any } = {}) {
    const g = globalThis as any;
    const saved = {
      document: g.document,
      localStorage: g.localStorage,
      sessionStorage: g.sessionStorage,
      confirm: g.confirm,
      location: g.location,
      addEventListener: g.addEventListener,
      XMLHttpRequest: g.XMLHttpRequest,
    };
    const els = new Map<string, any>(IDS.map((id) => [id, makeEl(id === 'send-folder' ? 'input' : 'div')]));
    els.get('send-folder').webkitdirectory = true;
    const storesEl = makeEl('div');
    els.get('send-over').querySelector = (sel: string) => (sel === '.stores' ? storesEl : null);
    const winListeners = new Map<string, ((ev: any) => void)[]>();
    const docListeners = new Map<string, ((ev: any) => void)[]>();
    const ls = makeStorage({ throwOnSet: opts.throwOnSet });
    const ss = makeStorage();
    if (opts.links) ls.map.set('odin-links', JSON.stringify(opts.links));
    if (opts.shown) ss.map.set('odin-shown', opts.shown);

    g.document = {
      visibilityState: 'visible',
      getElementById: (id: string) => els.get(id) ?? null,
      createElement: (tag: string) => makeEl(tag),
      addEventListener: (t: string, fn: (ev: any) => void) => docListeners.set(t, [...(docListeners.get(t) ?? []), fn]),
    };
    g.localStorage = ls;
    g.sessionStorage = ss;
    g.confirm = opts.confirm ?? (() => true);
    g.location = { origin: 'https://odin.prismwalls.com', host: 'odin.prismwalls.com' };
    g.addEventListener = (t: string, fn: (ev: any) => void) => winListeners.set(t, [...(winListeners.get(t) ?? []), fn]);
    if (opts.xhr) g.XMLHttpRequest = opts.xhr;

    vi.resetModules();
    const mod = await import('../../public/send.js');
    mod.startSender();

    const emitWin = (type: string, ev: any = {}) => {
      for (const fn of winListeners.get(type) ?? []) fn({ type, preventDefault() {}, ...ev });
    };
    const emitDoc = (type: string, ev: any = {}) => {
      for (const fn of docListeners.get(type) ?? []) fn({ type, ...ev });
    };
    const cleanup = () => {
      for (const [k, v] of Object.entries(saved)) {
        if (v === undefined) delete g[k];
        else g[k] = v;
      }
    };
    return { mod, els, storesEl, ls, ss, emitWin, emitDoc, cleanup };
  }

  it('clears words, link and QR from DOM and storage on Forget and cross-tab storage removal', async () => {
    const share = {
      id: 'SHARE001',
      words: 'tiger-taco-squad-bunch-latch',
      ownerSecret: 'sec1',
      expiresAt: '2099-01-01T12:00:00Z',
      name: 'a.txt',
    };
    const ctx = await mount({ links: [share], shown: share.id });
    try {
      expect(ctx.els.get('send-done').hidden).toBe(false);
      expect(ctx.els.get('send-words').children).toHaveLength(5);
      expect(ctx.els.get('send-link').value).toContain(share.words);
      expect(ctx.els.get('send-qr-path').getAttribute('d')).toBeTruthy();

      // Unrelated storage key does not disturb the open share.
      ctx.emitWin('storage', { key: 'other-key' });
      expect(ctx.els.get('send-done').hidden).toBe(false);

      // Forget clears DOM, localStorage and sessionStorage.
      ctx.els.get('send-forget').click();
      expect(ctx.els.get('send-done').hidden).toBe(true);
      expect(ctx.els.get('send-words').children).toHaveLength(0);
      expect(ctx.els.get('send-link').value).toBe('');
      expect(ctx.els.get('send-qr-path').getAttribute('d')).toBe('');
      expect(ctx.ls.map.has('odin-links')).toBe(false);
      expect(ctx.ss.map.has('odin-shown')).toBe(false);
    } finally {
      ctx.cleanup();
    }

    // Another tab forgetting the open share also clears the DOM here.
    const ctx2 = await mount({ links: [share], shown: share.id });
    try {
      ctx2.ls.map.delete('odin-links');
      ctx2.emitWin('storage', { key: 'odin-links' });
      expect(ctx2.els.get('send-done').hidden).toBe(true);
      expect(ctx2.els.get('send-words').children).toHaveLength(0);
      expect(ctx2.els.get('send-link').value).toBe('');
      expect(ctx2.els.get('send-qr-path').getAttribute('d')).toBe('');
      expect(ctx2.ss.map.has('odin-shown')).toBe(false);
    } finally {
      ctx2.cleanup();
    }
  });

  it('keeps an open link when an empty folder is dropped, and ignores non-positive setFreeMax', async () => {
    const share = {
      id: 'SHARE002',
      words: 'tiger-taco-squad-bunch-latch',
      ownerSecret: 'sec2',
      expiresAt: '2099-01-01T12:00:00Z',
      name: 'a.txt',
    };
    const ctx = await mount({ links: [share], shown: share.id });
    try {
      const emptyDir = droppedFolder('Empty', {});
      ctx.emitWin('drop', {
        dataTransfer: {
          types: ['Files'],
          items: [{ kind: 'file', webkitGetAsEntry: () => emptyDir, getAsFile: () => null }],
        },
      });
      await new Promise((r) => setTimeout(r, 10));
      expect(ctx.els.get('send-done').hidden).toBe(false);
      expect(ctx.els.get('send-status').textContent).toMatch(/empty/);

      ctx.els.get('send-max').textContent = '1 GB';
      ctx.mod.setFreeMax(0);
      ctx.mod.setFreeMax(-100);
      expect(ctx.els.get('send-max').textContent).toBe('1 GB');

      // Ended links are pruned from localStorage on visibilitychange.
      ctx.ls.map.set('odin-links', JSON.stringify([{ ...share, expiresAt: '2020-01-01T00:00:00Z' }]));
      ctx.emitDoc('visibilitychange');
      expect(ctx.ls.map.has('odin-links')).toBe(false);
      expect(ctx.els.get('send-done').hidden).toBe(true);
    } finally {
      ctx.cleanup();
    }
  });

  it('keeps files that are chosen while a dropped folder is still being read, and sends nothing before it is', async () => {
    const ctx = await mount();
    try {
      let finish = () => {};
      const slow = droppedFolder('Trip', { 'a.txt': 'one' });
      const { readEntries } = slow.createReader();
      slow.createReader = () => ({ readEntries: (ok: any) => void (finish = () => ((finish = () => ok([])), readEntries(ok))) });
      ctx.emitWin('drop', {
        dataTransfer: { types: ['Files'], items: [{ kind: 'file', webkitGetAsEntry: () => slow, getAsFile: () => null }] },
      });
      ctx.els.get('send-input').files = [file('b.txt', 'hi')];
      ctx.els.get('send-input').dispatchEvent({ type: 'change' });
      expect(ctx.els.get('send-total').textContent).toMatch(/^1 file,/);
      expect(ctx.els.get('send-go').disabled).toBe(true);
      for (let i = 0; i < 3; i++) {
        finish();
        await new Promise((r) => setTimeout(r, 5));
      }
      expect(ctx.els.get('send-total').textContent).toMatch(/^2 files,/);
      expect(ctx.els.get('send-go').disabled).toBe(false);
    } finally {
      ctx.cleanup();
    }
  });

  it('warns before leaving an unkept link on Send more files and refuses folder drops without reading them', async () => {
    let confirmCalls = 0;
    let allowLeave = false;
    class FakeXHR {
      status = 200;
      responseText = '';
      upload: any = {};
      onload: any;
      onloadend: any;
      url = '';
      open(_m: string, url: string) {
        this.url = url;
      }
      setRequestHeader() {}
      getResponseHeader() {
        return null;
      }
      send() {
        queueMicrotask(() => {
          if (this.url === '/api/v3/uploads') {
            this.responseText = JSON.stringify({
              id: 'UNKEPT01',
              ownerSecret: 'owner1',
              uploadToken: 'tok1',
              partSize: PART_SIZE,
              partCount: 1,
            });
          } else if (this.url.includes('/parts/')) {
            this.responseText = JSON.stringify({ n: 1, etag: '"e1"' });
          } else {
            this.responseText = JSON.stringify({ id: 'UNKEPT01', expiresAt: '2099-01-01T12:00:00Z' });
          }
          this.onload?.();
          this.onloadend?.();
        });
      }
    }
    const ctx = await mount({
      throwOnSet: true,
      confirm: () => (confirmCalls++, allowLeave),
      xhr: FakeXHR,
    });
    try {
      ctx.els.get('send-input').files = [file('a.txt', 'hi')];
      ctx.els.get('send-input').dispatchEvent({ type: 'change' });
      ctx.els.get('send-go').click();
      await expect.poll(() => ctx.els.get('send-done').hidden).toBe(false);
      expect(ctx.els.get('send-kept').textContent).toMatch(/can’t keep/);
      expect(ctx.ss.map.has('odin-shown')).toBe(false);

      // Dropping a folder while unkept refuses immediately without calling readEntries.
      let readCalled = false;
      ctx.emitWin('drop', {
        dataTransfer: {
          types: ['Files'],
          items: [
            {
              kind: 'file',
              webkitGetAsEntry: () => ({
                name: 'Huge',
                isDirectory: true,
                createReader: () => ({ readEntries: () => (readCalled = true) }),
              }),
              getAsFile: () => null,
            },
          ],
        },
      });
      expect(readCalled).toBe(false);
      expect(ctx.els.get('send-status').textContent).toMatch(/Send more files/);

      // Declining Send more files keeps the link on screen.
      ctx.els.get('send-again').click();
      expect(confirmCalls).toBe(1);
      expect(ctx.els.get('send-done').hidden).toBe(false);

      // Confirming leaves and clears the DOM.
      allowLeave = true;
      ctx.els.get('send-again').click();
      expect(confirmCalls).toBe(2);
      expect(ctx.els.get('send-done').hidden).toBe(true);
      expect(ctx.els.get('send-link').value).toBe('');
    } finally {
      ctx.cleanup();
    }
  });

  it('refreshes expiry text overnight while visible and guards expired Show/Copy clicks', async () => {
    vi.useFakeTimers();
    try {
      const start = new Date(2026, 11, 29, 14, 0).getTime();
      vi.setSystemTime(start);
      const share = {
        id: 'OVERNT01',
        words: 'tiger-taco-squad-bunch-latch',
        ownerSecret: 'sec1',
        expiresAt: new Date(2026, 11, 30, 14, 0).toISOString(),
        name: 'photo.jpg',
      };
      const ctx = await mount({ links: [share], shown: share.id });
      const copied: string[] = [];
      const g = globalThis as any;
      const savedClipboard = g.navigator?.clipboard;
      Object.defineProperty(g.navigator, 'clipboard', {
        configurable: true,
        value: { writeText: (t: string) => (copied.push(t), Promise.resolve()) },
      });
      try {
        expect(ctx.els.get('send-expiry').textContent).toBe('The link and the words expire tomorrow.');
        expect(ctx.els.get('send-links-list').children[0].children[0].children[1].textContent).toBe('Expires tomorrow');

        // Left visible overnight (no visibilitychange or pageshow): ticks to next morning.
        vi.setSystemTime(new Date(2026, 11, 30, 9, 0).getTime());
        vi.advanceTimersByTime(60_000);
        expect(ctx.els.get('send-expiry').textContent).toBe('The link and the words expire in 5 hours.');
        expect(ctx.els.get('send-links-list').children[0].children[0].children[1].textContent).toBe('Expires in 5 hours');

        // Expires right before clicking Copy link (before the next tick): resets instead of saying "in 1 minute".
        vi.setSystemTime(new Date(2026, 11, 30, 14, 0, 1).getTime());
        ctx.els.get('send-copy').click();
        expect(copied).toEqual([]);
        expect(ctx.els.get('send-done').hidden).toBe(true);
        expect(ctx.els.get('send-status').textContent).toBe('This link has ended.');

        // A remembered link that expires while visible is dropped when Show is clicked.
        const fresh = { ...share, id: 'OVERNT02', expiresAt: new Date(2026, 11, 30, 15, 0).toISOString() };
        ctx.ls.map.set('odin-links', JSON.stringify([fresh]));
        ctx.emitWin('storage', { key: 'odin-links' });
        expect(ctx.els.get('send-links').hidden).toBe(false);
        vi.setSystemTime(new Date(2026, 11, 30, 15, 0, 1).getTime());
        ctx.els.get('send-links-list').children[0].children[1].click(); // Show
        expect(ctx.els.get('send-done').hidden).toBe(true);
        expect(ctx.els.get('send-links').hidden).toBe(true);
      } finally {
        if (savedClipboard === undefined) delete g.navigator.clipboard;
        else Object.defineProperty(g.navigator, 'clipboard', { configurable: true, value: savedClipboard });
        ctx.cleanup();
      }
    } finally {
      vi.useRealTimers();
    }
  });

  it('keeps another share usable when Delete now finishes after the view changed', async () => {
    const shareA = {
      id: 'SHAREA01',
      words: 'tiger-taco-squad-bunch-latch',
      ownerSecret: 'secA',
      expiresAt: '2099-01-01T12:00:00Z',
      name: 'a.txt',
    };
    const shareB = {
      id: 'SHAREB02',
      words: 'apple-river-cloud-stone-flame',
      ownerSecret: 'secB',
      expiresAt: '2099-01-01T12:00:00Z',
      name: 'b.txt',
    };
    let finishDelete!: () => void;
    class DeferredDeleteXHR {
      status = 204;
      responseText = '';
      upload: any = {};
      onload: any;
      onloadend: any;
      open() {}
      setRequestHeader() {}
      getResponseHeader() {
        return null;
      }
      send() {
        finishDelete = () => {
          this.onload?.();
          this.onloadend?.();
        };
      }
    }
    const ctx = await mount({ links: [shareA, shareB], shown: shareA.id, xhr: DeferredDeleteXHR });
    try {
      ctx.els.get('send-delete').click();
      expect(ctx.els.get('send-delete').disabled).toBe(true);

      // Leave A and open B while A's DELETE is still in flight.
      ctx.els.get('send-again').click();
      ctx.els.get('send-links-list').children[1].children[1].click(); // Show B
      expect(ctx.els.get('send-link').value).toContain(shareB.words);
      expect(ctx.els.get('send-delete').disabled).toBe(false);

      // A's DELETE finishes: A is dropped from storage, B stays open and usable.
      finishDelete();
      await expect.poll(() => JSON.parse(ctx.ls.map.get('odin-links') ?? '[]').map((v: any) => v.id)).toEqual([shareB.id]);
      expect(ctx.els.get('send-done').hidden).toBe(false);
      expect(ctx.els.get('send-link').value).toContain(shareB.words);
      expect(ctx.els.get('send-delete').disabled).toBe(false);
    } finally {
      ctx.cleanup();
    }
  });
});
