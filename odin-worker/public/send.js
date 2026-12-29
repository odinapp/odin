// Sending from the front page: pick, check, encrypt here, upload. Same format and server calls as the app
// (packages/odin_core), so a share made here opens in the app, the CLI and the receive page.
import {
  PART_SIZE,
  ctLen,
  deriveKeys,
  newWords,
  partCountFor,
  sealManifest,
  sealPart,
  wordsId,
} from './odin-v3.js';
import { TransferRate, formatBytes, progressText, sanitizeDisplayText } from './format.js';
import { qrPath } from './qr.js';

/** The most this page sends, if /api/v3/config allows as much: the largest size tested, and too small to need zip64. */
export const BROWSER_MAX = 1024 ** 3;
/** Same as maxShareEntries in upload_preparation.dart. */
export const MAX_FILES = 10000;
const PARALLEL_PARTS = 3;
const MAX_TRIES = 6;
/** Tries for a request that gets no answer once the upload runs: over half an hour, so a dropped connection doesn't throw away 1 GB. */
const MAX_LOST = 200;
/** The server lets a network start a few uploads a minute. This many waits of a minute is a class of 50. */
const MAX_TURNS = 10;
const MAX_WAIT_S = 60;
const STALL_MS = 60_000;
const SHOWN_FILES = 100;

// ---- Zip -------------------------------------------------------------------

const UTF8 = new TextEncoder();
const CRC_TABLE = Uint32Array.from({ length: 256 }, (_, n) => {
  for (let k = 0; k < 8; k++) n = n & 1 ? 0xedb88320 ^ (n >>> 1) : n >>> 1;
  return n;
});

export function crc32(bytes, crc = 0) {
  let c = ~crc;
  for (let i = 0; i < bytes.length; i++) c = CRC_TABLE[(c ^ bytes[i]) & 0xff] ^ (c >>> 8);
  return ~c >>> 0;
}

/** Keeps each path segment inside the unpack folder: no slashes, NULs, drive prefix, ".", ".." or empty segments. */
function cleanName(name) {
  const s = String(name ?? '').replace(/[\\/\0]/g, '_');
  if (!s || s === '.' || s === '..') return '_';
  return /^[A-Za-z]:$/.test(s) ? `${s[0]}_` : s;
}

/** "a.txt", then "a (1).txt" when the name is taken. Same as _uniqueName in upload_preparation.dart. */
function unique(paths, isFolder = () => false) {
  const used = new Set();
  return paths.map((base, i) => {
    const dot = isFolder(i) ? -1 : base.lastIndexOf('.');
    const cut = dot > base.lastIndexOf('/') + 1 ? dot : base.length;
    let name = base;
    for (let n = 1; used.has(name); n++) name = `${base.slice(0, cut)} (${n})${base.slice(cut)}`;
    used.add(name);
    return name;
  });
}

/**
 * One thing that was picked: a file, or a folder with every file under it. `path` is inside the folder.
 * @typedef {{ name: string, folder: boolean, files: { file: File, path: string[] }[] }} Pick
 */

/** @returns {Pick} */
export const filePick = (file) => ({ name: file.name, folder: false, files: [{ file, path: [] }] });

/** Picks from a folder input. A browser that can't choose folders gives plain files. */
export function folderPicks(files) {
  const folders = new Map();
  const picks = [];
  for (const file of files) {
    const [name, ...path] = (file.webkitRelativePath || '').split('/').filter(Boolean);
    if (path.length === 0) {
      picks.push(filePick(file));
      continue;
    }
    if (!folders.has(name)) {
      folders.set(name, { name, folder: true, files: [] });
      picks.push(folders.get(name));
    }
    folders.get(name).files.push({ file, path });
  }
  return picks;
}

/** Reads a dropped folder (a FileSystemDirectoryEntry). Stops just past MAX_FILES, which is refused anyway. */
export async function readFolder(root) {
  const files = [];
  const walk = async (dir, path) => {
    const reader = dir.createReader();
    for (;;) {
      if (files.length > MAX_FILES) return;
      const batch = await new Promise((ok, no) => reader.readEntries(ok, no)); // Chrome gives 100 at a time.
      if (batch.length === 0) break;
      for (const entry of batch) {
        if (files.length > MAX_FILES) return;
        const at = [...path, entry.name];
        if (entry.isDirectory) await walk(entry, at);
        else if (typeof entry.file === 'function') files.push({ file: await new Promise((ok, no) => entry.file(ok, no)), path: at });
      }
    }
  };
  await walk(root, []);
  return { name: root.name, folder: true, files };
}

/** Every file with its name in the share. Same names as _collectInputs in upload_preparation.dart. */
export function shareEntries(picks) {
  const tops = unique(picks.map((p) => cleanName(p.name)), (i) => picks[i].folder);
  const files = picks.flatMap((pick, i) => {
    // The zip of a lone folder has the folder's name, and unpacks into a folder called that.
    const root = pick.folder && picks.length === 1 ? [] : [tops[i]];
    return pick.files.map(({ file, path }) => ({ file, path: [...root, ...path.map(cleanName)].join('/') }));
  });
  const paths = unique(files.map((f) => f.path));
  return files.map(({ file }, i) => ({ file, path: paths[i] }));
}

function dosTime(ms) {
  const d = new Date(ms);
  const year = d.getUTCFullYear();
  if (!(year >= 1980)) return [0, (1 << 5) | 1];
  if (year > 2107) return [(23 << 11) | (59 << 5) | 29, (127 << 9) | (12 << 5) | 31];
  return [
    (d.getUTCHours() << 11) | (d.getUTCMinutes() << 5) | (d.getUTCSeconds() >> 1),
    ((year - 1980) << 9) | ((d.getUTCMonth() + 1) << 5) | d.getUTCDate(),
  ];
}

const isZipped = (picks) => picks.length > 1 || picks.some((p) => p.folder);

/** Bytes that will be sent for these picks: the file itself, or the size of the zip that zipFiles makes. */
export function sendSize(picks) {
  if (!isZipped(picks)) return picks[0].files[0].file.size;
  return shareEntries(picks).reduce((n, { file, path }) => n + file.size + 76 + 2 * UTF8.encode(path).length, 22);
}

/**
 * An uncompressed zip as a Blob that points at the files, so nothing is copied into memory. Same layout as
 * virtual_zip.dart, without zip64: BROWSER_MAX is far below 4 GB.
 */
export async function zipFiles(entries, signal) {
  const parts = [];
  const directory = [];
  let offset = 0;
  for (const { file, path } of entries) {
    let crc = 0;
    for (let at = 0; at < file.size; at += PART_SIZE) {
      signal?.throwIfAborted();
      crc = crc32(new Uint8Array(await file.slice(at, at + PART_SIZE).arrayBuffer()), crc);
    }
    const name = UTF8.encode(path);
    const [time, date] = dosTime(file.lastModified);
    // The 26 bytes both headers share: version, flags (0x0800 = UTF-8 name), store, time, sizes, name length.
    const common = new DataView(new ArrayBuffer(26));
    common.setUint16(0, 20, true);
    common.setUint16(2, name.some((b) => b >= 0x80) ? 0x0800 : 0, true);
    common.setUint16(6, time, true);
    common.setUint16(8, date, true);
    common.setUint32(10, crc, true);
    common.setUint32(14, file.size, true);
    common.setUint32(18, file.size, true);
    common.setUint16(22, name.length, true);
    parts.push(new Uint8Array([0x50, 0x4b, 3, 4]), common.buffer, name, file);
    const tail = new DataView(new ArrayBuffer(14)); // comment, disk, attributes: all 0, then the offset
    tail.setUint32(10, offset, true);
    directory.push(new Uint8Array([0x50, 0x4b, 1, 2, 20, 0]), common.buffer, tail.buffer, name);
    offset += 30 + name.length + file.size;
  }
  const directorySize = directory.reduce((n, p) => n + p.byteLength, 0);
  const end = new DataView(new ArrayBuffer(22));
  end.setUint32(0, 0x06054b50, true);
  end.setUint16(8, entries.length, true);
  end.setUint16(10, entries.length, true);
  end.setUint32(12, directorySize, true);
  end.setUint32(16, offset, true);
  return new Blob([...parts, ...directory, end.buffer]);
}

/** What to encrypt and the manifest that describes it, as prepareVirtualSource in upload_preparation.dart. */
export async function prepare(picks, signal) {
  const entries = shareEntries(picks);
  const zipped = isZipped(picks);
  const source = zipped ? await zipFiles(entries, signal) : entries[0].file;
  const zipName = picks.length === 1 ? `${cleanName(picks[0].name)}.zip` : 'Odin files.zip';
  return {
    source,
    manifest: {
      name: zipped ? zipName : entries[0].path,
      size: source.size,
      zipped,
      fileCount: entries.length,
      files: entries.map(({ file, path }) => ({ path, size: file.size })),
    },
  };
}

// ---- Upload ----------------------------------------------------------------

function b64url(bytes) {
  let s = '';
  for (const b of bytes) s += String.fromCharCode(b);
  return btoa(s).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
}

/** One HTTP request. XMLHttpRequest, because fetch cannot report upload progress. */
function xhrRequest({ method, url, headers = {}, body, signal, onProgress }) {
  return new Promise((resolve, reject) => {
    signal?.throwIfAborted();
    const xhr = new XMLHttpRequest();
    const abort = () => xhr.abort();
    let stall;
    const alive = () => {
      clearTimeout(stall);
      stall = setTimeout(abort, STALL_MS);
    };
    xhr.open(method, url);
    for (const [k, v] of Object.entries(headers)) xhr.setRequestHeader(k, v);
    xhr.upload.onprogress = (e) => {
      alive();
      onProgress?.(e.loaded);
    };
    xhr.onload = () => {
      let json = null;
      try {
        json = JSON.parse(xhr.responseText);
      } catch {}
      resolve({ status: xhr.status, json, retryAfter: Math.max(0, Number(xhr.getResponseHeader('Retry-After')) || 0) });
    };
    xhr.onerror = () => reject(new Error('network'));
    xhr.onabort = () => reject(signal?.aborted ? signal.reason : new Error('network'));
    xhr.onloadend = () => {
      clearTimeout(stall);
      signal?.removeEventListener('abort', abort);
    };
    signal?.addEventListener('abort', abort);
    alive();
    xhr.send(body);
  });
}

const wait = (ms, signal) =>
  new Promise((resolve, reject) => {
    signal?.throwIfAborted();
    const done = () => {
      clearTimeout(timer);
      signal?.removeEventListener('abort', done);
      if (signal?.aborted) reject(signal.reason);
      else resolve();
    };
    const timer = setTimeout(done, ms);
    signal?.addEventListener('abort', done);
  });

/** A failed request. `status` 0: no answer. */
function sendFailure(res) {
  return Object.assign(new Error('send failed'), { status: res?.status ?? 0, code: res?.json?.error ?? '' });
}

/**
 * Encrypts `source` and uploads it as a new share. Returns {id, words, ownerSecret, expiresAt}.
 * A cancelled or failed upload is deleted from the server. `onTurn` hears how long the server asks this network to
 * wait before its next upload. `request` and `sleep` are replaced in tests.
 * @param {{
 *   source: Blob, manifest: Record<string, any>, once?: boolean, signal?: AbortSignal, onProgress?: (done: number, total: number) => void,
 *   onTurn?: (ms: number) => void,
 *   request?: (r: any) => Promise<any>, sleep?: (ms: number, signal?: AbortSignal) => Promise<void>,
 * }} options
 * @returns {Promise<{ id: string, words: string, ownerSecret: string, expiresAt: string }>}
 */
export async function uploadShare({ source, manifest, once = false, signal, onProgress, onTurn, request = xhrRequest, sleep = wait }) {
  const stop = new AbortController(); // The user cancelling, or one part failing for good, stops every request.
  const cancel = () => stop.abort(signal.reason);
  signal?.throwIfAborted();
  signal?.addEventListener('abort', cancel);

  async function call(options, maxLost = MAX_LOST) {
    let lost = 0;
    let errors = 0;
    let turns = 0;
    for (;;) {
      stop.signal.throwIfAborted();
      let res = null;
      try {
        res = await request({ ...options, signal: stop.signal });
      } catch (e) {
        if (stop.signal.aborted) throw e;
      }
      if (res && res.status >= 200 && res.status < 300 && res.json) return res.json;
      if (res?.json?.error === 'daily_limit') throw sendFailure(res);
      const after = Math.max(0, res?.retryAfter ?? 0);
      if (after > MAX_WAIT_S) throw sendFailure(res);
      if (res?.status === 429 && after > 0) {
        if (turns >= MAX_TURNS) throw sendFailure(res);
        turns++;
        onTurn?.(after * 1000);
        await sleep(after * 1000, stop.signal);
        continue;
      }
      // An unreadable 2xx is a broken reply from something in between: ask again.
      const retry = !res || res.status === 429 || res.status >= 500 || res.status < 300;
      if (res) errors++;
      else lost++;
      if (!retry || errors >= MAX_TRIES || lost >= maxLost) throw sendFailure(res);
      const backoff = Math.min(15_000, 1000 * 2 ** (lost + errors - 1)) * (0.5 + Math.random() / 2);
      await sleep(Math.max(after * 1000, backoff), stop.signal);
    }
  }

  try {
    const ctSize = ctLen(source.size);
    const partCount = partCountFor(ctSize);
    let words;
    let keys;
    let job;
    for (let tries = 1; !job; tries++) {
      words = newWords();
      const salt = crypto.getRandomValues(new Uint8Array(16));
      keys = await deriveKeys(words, salt);
      const body = {
        id: await wordsId(words),
        ctSize,
        expiryDays: 1,
        salt: b64url(salt),
        manifest: b64url(await sealManifest(keys, manifest)),
        ...(once && { once: true }),
      };
      signal?.throwIfAborted();
      try {
        job = await call(
          {
            method: 'POST',
            url: '/api/v3/uploads',
            headers: { 'Content-Type': 'application/json' },
            body: JSON.stringify(body),
          },
          MAX_TRIES, // Nothing is uploaded yet, so say soon that there is no connection.
        );
      } catch (e) {
        // Another share already uses these words: take new ones, and so a new key.
        if (e?.status !== 409 || tries >= 3) throw e;
      }
    }

    const base = `/api/v3/uploads/${job.id}`;
    const auth = { Authorization: `Bearer ${job.uploadToken}` };
    try {
      if (job.partCount !== partCount || job.partSize !== PART_SIZE) throw sendFailure(null);
      const parts = [];
      const sent = new Array(partCount).fill(0);
      let next = 1;
      const report = (n, bytes) => {
        sent[n - 1] = bytes;
        onProgress?.(sent.reduce((a, b) => a + b, 0), ctSize);
      };
      const worker = async () => {
        while (next <= partCount && !stop.signal.aborted) {
          const n = next++;
          const body = await sealPart(keys, source, n);
          const { etag } = await call({
            method: 'PUT',
            url: `${base}/parts/${n}`,
            headers: { ...auth, 'Content-Type': 'application/octet-stream' },
            body,
            onProgress: (bytes) => report(n, Math.min(bytes, body.length)),
          });
          report(n, body.length);
          parts[n - 1] = { n, etag };
        }
      };
      await Promise.all(
        Array.from({ length: Math.min(PARALLEL_PARTS, partCount) }, () =>
          worker().catch((e) => {
            stop.abort();
            throw e;
          }),
        ),
      );
      const { expiresAt } = await call({
        method: 'POST',
        url: `${base}/complete`,
        headers: { ...auth, 'Content-Type': 'application/json' },
        body: JSON.stringify({ parts }),
      });
      return { id: job.id, words, ownerSecret: job.ownerSecret, expiresAt };
    } catch (e) {
      // Best effort: the server drops an unfinished upload after a day anyway.
      request(deleteRequest(job)).catch(() => {});
      throw e;
    }
  } finally {
    signal?.removeEventListener('abort', cancel);
  }
}

const deleteRequest = ({ id, ownerSecret }) => ({
  method: 'DELETE',
  url: `/api/v3/uploads/${id}`,
  headers: { Authorization: `Bearer ${ownerSecret}` },
});

/** Plain words for a failed upload. */
export function sendError(e) {
  if (e?.name === 'NotReadableError' || e?.name === 'NotFoundError' || /file changed/.test(e?.message ?? '')) {
    return 'A file changed or was moved. Remove it from the list and choose it again.';
  }
  if (/name is too long/.test(e?.message ?? '')) return 'That file name is too long. Rename the file and choose it again.';
  if (e?.code === 'one-download links are not available') {
    return "One-download links don't work right now. Untick that option and send again.";
  }
  if (e?.code === 'daily_limit') {
    return 'People on this network have sent a lot today. Free sending starts again tomorrow.';
  }
  if (e?.status === 429) return 'Too many uploads from this network. Wait a minute, then send again.';
  if (e?.status === 413) return 'These files are too big to send free right now.';
  if (e?.status === 0) return 'The connection dropped. Check it, then send again.';
  if (e?.status) return 'Something went wrong on our side. Try again in a moment.';
  return 'Something went wrong in this browser. Reload the page and try again.';
}

/** What to say when the files don't fit, or null. */
export function tooBig(size, freeMax) {
  const max = Math.min(BROWSER_MAX, freeMax);
  if (size <= max) return null;
  return size <= freeMax
    ? `This page sends up to ${limitText(max)}. The free app can send these.`
    : `Free sends up to ${limitText(max)}. Odin Pro in the app sends up to 5 GB.`;
}

const limitText = (bytes) => formatBytes(bytes).replace('.0 ', ' ');

/** "in 40 minutes", "in 5 hours", "tomorrow" or "in 7 days", by this device's calendar. Same rules as linkExpiryLabel in the app. */
export function endText(expiresAt, now = Date.now()) {
  const end = new Date(expiresAt);
  const today = new Date(now);
  const minutes = Math.max(1, Math.round((end - today) / 60000));
  if (minutes < 60) return `in ${minutes} ${minutes === 1 ? 'minute' : 'minutes'}`;
  const hours = Math.round(minutes / 60);
  // UTC, because a local day is 23 or 25 hours long when the clocks change.
  const days = (Date.UTC(end.getFullYear(), end.getMonth(), end.getDate()) - Date.UTC(today.getFullYear(), today.getMonth(), today.getDate())) / 86400000;
  if (days < 1 || hours < 12) return `in ${hours} ${hours === 1 ? 'hour' : 'hours'}`;
  return days === 1 ? 'tomorrow' : `in ${days} days`;
}

/** The words and where to type them. With the link, because every receiver finds a link in pasted text, but not words. */
export const wordsMessage = (words, host, link) => `${words.replaceAll('-', ' ')}\nType these 5 words at ${host}, or open ${link}`;

/** The remembered shares in `raw` that still work. */
export function liveLinks(raw, now = Date.now()) {
  try {
    const parsed = JSON.parse(raw ?? '[]');
    if (!Array.isArray(parsed)) return [];
    const seen = new Set();
    return parsed.filter((v) => {
      if (
        typeof v?.id !== 'string' ||
        !v.id ||
        seen.has(v.id) ||
        typeof v.words !== 'string' ||
        !v.words ||
        typeof v.ownerSecret !== 'string' ||
        !v.ownerSecret ||
        typeof v.expiresAt !== 'string' ||
        !(Date.parse(v.expiresAt) > now)
      ) {
        return false;
      }
      seen.add(v.id);
      return true;
    });
  } catch {
    return [];
  }
}

// ---- Page ------------------------------------------------------------------

const $ = (id) => document.getElementById(id);
const LINKS_KEY = 'odin-links'; // localStorage: the shares sent from this browser, newest first, until they end.
const SHOWN_KEY = 'odin-shown'; // sessionStorage: the id of the share this tab shows, so a reload shows it again.

/** @type {Pick[]} */
let picks = [];
let reading = false; // Set while a dropped folder is read.
let freeMax = Infinity;
let ctrl = null; // Set while sending.
let sent = null;
let kept = true; // Whether this browser remembers `sent`.
let wakeLock = null;
let statusTimer = null;
let statusDone = false;
const STATUS_POLL_MS = 20_000;
let expiryTimer = null;
const EXPIRY_TICK_MS = 60_000;

function stopStatusPoll() {
  if (statusTimer !== null) clearInterval(statusTimer);
  statusTimer = null;
}

function stopExpiryTick() {
  if (expiryTimer !== null) clearInterval(expiryTimer);
  expiryTimer = null;
}

function syncExpiryTick(hasLinks) {
  if (!sent && !hasLinks) return stopExpiryTick();
  if (expiryTimer !== null) return;
  expiryTimer = setInterval(() => {
    if (typeof document === 'undefined') return stopExpiryTick();
    // Not while someone is on a button in the list: drawing it again would take the focus away.
    if (document.visibilityState === 'visible' && !document.activeElement?.closest?.('#send-links-list')) syncLinks();
  }, EXPIRY_TICK_MS);
}

function statusText(data, once) {
  if (typeof data?.opened !== 'boolean') return null;
  if (data.downloaded === true) return once ? 'Downloaded. The link has stopped working.' : 'Downloaded';
  return data.opened ? 'Opened, not downloaded yet' : 'Not opened yet';
}

async function pollStatus() {
  const share = sent;
  if (!share?.id || !share?.ownerSecret || statusDone) return stopStatusPoll();
  if (!(Date.parse(share.expiresAt) > Date.now())) return syncLinks();
  if (document.visibilityState !== 'visible') return;
  try {
    const res = await fetch(`/api/v3/uploads/${share.id}`, {
      cache: 'no-store',
      headers: { Authorization: `Bearer ${share.ownerSecret}` },
    });
    if (sent !== share || !res.ok) return;
    const data = await res.json();
    if (sent !== share) return;
    const text = statusText(data, share.once === true);
    if (text === null) return;
    $('send-seen').textContent = text;
    $('send-seen').hidden = false;
    if (data.downloaded === true) {
      statusDone = true;
      stopStatusPoll();
    }
  } catch {}
}

function startStatusPoll() {
  stopStatusPoll();
  statusDone = false;
  $('send-seen').textContent = '';
  $('send-seen').hidden = true;
  if (!sent?.id || !sent?.ownerSecret) return;
  pollStatus();
  statusTimer = setInterval(() => {
    if (document.visibilityState === 'visible') pollStatus();
  }, STATUS_POLL_MS);
}
const deleting = new Set(); // Share ids with an in-flight DELETE.

/** Only the MIME types of up to 8 files, never their names, for the decorative 3D box. */
export function fileKinds(list) {
  return list.slice(0, 8).map((f) => ({ type: String(f?.type ?? '') }));
}

/** Tells the 3D box (scene/scene.js) what is going on. Nothing here depends on it. */
const tell = (type, detail) => {
  try {
    $('send')?.dispatchEvent(new CustomEvent(type, { detail }));
  } catch {}
};

function show(state) {
  if (state !== 'done') stopStatusPoll();
  for (const s of ['pick', 'ready', 'sending', 'done']) $(`send-${s}`).hidden = s !== state;
  $('send-title').textContent = { pick: 'Send files', ready: 'Ready to send', sending: 'Sending', done: 'Ready to share' }[state];
}

function say(text, error = false) {
  $('send-status').textContent = text;
  $('send-status').className = error ? 'error' : '';
}

function readLinks() {
  try {
    return liveLinks(localStorage.getItem(LINKS_KEY));
  } catch {
    return [];
  }
}

/** False when this browser can't keep them. */
function saveLinks(links) {
  try {
    if (links.length) localStorage.setItem(LINKS_KEY, JSON.stringify(links));
    else localStorage.removeItem(LINKS_KEY);
    return true;
  } catch {
    return false;
  }
}

const dropLink = (id) => saveLinks(readLinks().filter((v) => v.id !== id));

function setShown(id) {
  try {
    if (id) sessionStorage.setItem(SHOWN_KEY, id);
    else sessionStorage.removeItem(SHOWN_KEY);
  } catch {}
}

function getShown() {
  try {
    return sessionStorage.getItem(SHOWN_KEY);
  } catch {
    return null;
  }
}

function linkButton(text, label, onClick) {
  const button = document.createElement('button');
  button.type = 'button';
  button.className = 'link';
  button.textContent = text;
  button.setAttribute('aria-label', label);
  button.addEventListener('click', onClick);
  return button;
}

function renderLinks(links = readLinks()) {
  $('send-links').hidden = links.length === 0;
  $('send-links-list').replaceChildren(
    ...links.map((share) => {
      const li = document.createElement('li');
      const what = document.createElement('span');
      const until = document.createElement('small');
      const name = (typeof share.name === 'string' ? sanitizeDisplayText(share.name) : '') || 'Your files';
      until.textContent = `Expires ${endText(share.expiresAt)}`;
      what.append(name, until);
      li.append(
        what,
        linkButton('Show', `Show the link for ${name}`, () => {
          openShare(share);
          $('send-title').focus();
        }),
        linkButton('Forget', `Forget the link for ${name}`, () => forget(share)),
      );
      return li;
    }),
  );
  syncExpiryTick(links.length > 0);
}

/** Another tab may have deleted or forgotten a share, and a page kept open must not show one that has ended. */
function syncLinks(ev) {
  if (ev?.type === 'storage' && ev.key !== null && ev.key !== LINKS_KEY) return;
  let raw = null;
  let unreadable = false;
  try {
    raw = localStorage.getItem(LINKS_KEY);
  } catch {
    unreadable = true;
  }
  const links = unreadable ? [] : liveLinks(raw);
  if (!unreadable && ev?.type !== 'storage' && raw !== null && raw !== (links.length ? JSON.stringify(links) : '')) {
    saveLinks(links);
  }
  renderLinks(links);
  if (!sent) return;
  const gone =
    kept && !unreadable ? !links.some((v) => v.id === sent.id) : !(Date.parse(sent.expiresAt) > Date.now());
  if (gone) reset();
  else showExpiry();
}

function forget(share) {
  if (!share) return;
  if (!confirm('Forget this link in this browser? It works until it ends, but you can no longer see it or delete the files here.')) return;
  dropLink(share.id);
  reset();
  say('Forgotten. The link still works until it ends.');
  $('send-choose').focus();
}

function renderFiles() {
  if (picks.length === 0) return show('pick');
  const rows = picks.slice(0, SHOWN_FILES).map((pick, i) => {
    const li = document.createElement('li');
    const name = document.createElement('span');
    const size = document.createElement('span');
    const label = sanitizeDisplayText(pick.name);
    name.textContent = pick.folder ? `${label} (${countText(pick.files.length)})` : label;
    size.textContent = formatBytes(pick.files.reduce((n, f) => n + f.file.size, 0));
    const remove = linkButton('Remove', `Remove ${label}`, () => {
      picks.splice(i, 1);
      say('');
      renderFiles();
      (picks.length ? $('send-title') : $('send-choose')).focus();
    });
    li.append(name, size, remove);
    return li;
  });
  if (picks.length > SHOWN_FILES) {
    const li = document.createElement('li');
    li.textContent = `and ${picks.length - SHOWN_FILES} more`;
    rows.push(li);
  }
  $('send-list').replaceChildren(...rows);
  const size = sendSize(picks);
  const count = picks.reduce((n, p) => n + p.files.length, 0);
  $('send-total').textContent = `${countText(count)}, ${formatBytes(size)}`;
  const problem = count > MAX_FILES ? 'That is more than 10,000 files. Send them in smaller groups.' : tooBig(size, freeMax);
  $('send-over').hidden = problem === null;
  $('send-over-text').textContent = problem ?? '';
  const stores = $('send-over').querySelector?.('.stores');
  if (stores) stores.hidden = count > MAX_FILES;
  $('send-go').disabled = reading || problem !== null;
  show('ready');
}

const countText = (n) => (n === 1 ? '1 file' : `${n.toLocaleString('en')} files`);

/** @param {Pick[]} added */
function addPicks(added) {
  if (ctrl || added.length === 0) return;
  if (sent && !kept) return say('Choose “Send more files” first. This browser can’t keep this link.');
  const full = added.filter((p) => p.files.length > 0);
  if (full.length === 0) return say('That folder is empty. Choose a folder with files in it.', true);
  if (sent) reset();
  const list = full.flatMap((p) => p.files.map((f) => f.file));
  picks.push(...full);
  const empty = full.length < added.length;
  say(empty ? 'That folder is empty. Choose a folder with files in it.' : '', empty);
  renderFiles();
  tell('odin-files', fileKinds(list));
  $('send-title').focus();
}

/** Files and folders from a drop. */
async function addDropped(items) {
  if (ctrl || reading) return;
  if (sent && !kept) return say('Choose “Send more files” first. This browser can’t keep this link.');
  // Both are gone after this event.
  const dropped = items
    .map((i) => ({ entry: i.webkitGetAsEntry?.(), file: i.getAsFile() }))
    .filter((d) => d.entry?.isDirectory || d.file);
  if (!dropped.some((d) => d.entry?.isDirectory)) return addPicks(dropped.map((d) => filePick(d.file)));
  reading = true;
  if (picks.length) $('send-go').disabled = true;
  say('Reading the folder…');
  let added = null;
  try {
    added = await Promise.all(dropped.map((d) => (d.entry?.isDirectory ? readFolder(d.entry) : filePick(d.file))));
  } catch {
    say('This browser could not read that folder. Zip it, then choose the zip.', true);
  } finally {
    reading = false;
  }
  if (added) addPicks(added);
  else if (!ctrl && !sent && picks.length) renderFiles();
}

function reset() {
  sent = null;
  kept = true;
  picks = [];
  setShown(null);
  $('send-words').replaceChildren();
  $('send-link').value = '';
  $('send-qr-path').setAttribute('d', '');
  $('send-note').value = '';
  $('send-once').checked = false;
  stopStatusPoll();
  say('');
  renderLinks();
  show('pick');
  tell('odin-progress', 0);
}

function openShare(share) {
  if (!(Date.parse(share.expiresAt) > Date.now())) return syncLinks();
  sent = share;
  setShown(kept ? share.id : null);
  say('');
  showDone();
  syncExpiryTick(true);
}

/** Set again when the page comes back, because "tomorrow" is wrong the next day. */
function showExpiry() {
  const expiry = endText(sent.expiresAt);
  $('send-expiry').textContent = sent.once ? `The link works for one download and expires ${expiry}.` : `The link and the words expire ${expiry}.`;
}

function showDone() {
  $('send-words').replaceChildren(
    ...sent.words.split('-').map((w) => {
      const li = document.createElement('li');
      li.textContent = w;
      return li;
    }),
  );
  const link = `${location.origin}/d/#${sent.words}`;
  const qr = qrPath(link);
  $('send-link').value = link;
  $('send-host').textContent = location.host;
  $('send-qr').toggleAttribute('hidden', qr === null); // An SVG has no `hidden` property.
  $('send-scan-note').hidden = qr === null;
  $('send-qr-path').setAttribute('d', qr ?? '');
  showExpiry();
  $('send-kept').textContent = kept
    ? 'This browser keeps the link until it ends.'
    : 'This browser can’t keep the link. Copy it before you close this page.';
  $('send-forget').hidden = !kept;
  $('send-delete').disabled = deleting.has(sent.id);
  show('done');
  startStatusPoll();
}

/** Must run inside the tap, or browsers refuse the clipboard. */
function copy(text, done) {
  const failed = () => {
    $('send-link').focus();
    $('send-link').select();
    say('Copying is blocked here. Copy the link from the box.');
  };
  const copied = () => {
    say(done);
    $('send-status').scrollIntoView({ block: 'nearest' }); // The card can be taller than the window.
  };
  try {
    navigator.clipboard.writeText(text).then(copied, failed);
  } catch {
    failed();
  }
}

async function keepAwake() {
  try {
    if (ctrl && !wakeLock && document.visibilityState === 'visible') {
      const lock = await navigator.wakeLock?.request('screen');
      if (!lock) return;
      if (!ctrl) return void lock.release();
      wakeLock = lock;
      lock.addEventListener('release', () => (wakeLock = null));
    }
  } catch {}
}

/** Cleans and caps a sender-typed name or note before sealing. Matches senderText in file_info.dart. */
export function cleanSenderText(raw, max, lines = false) {
  if (typeof raw !== 'string') return null;
  const clean = (lines ? raw.split(/\r\n|\r|\n/) : [raw])
    .map((line) => sanitizeDisplayText(line).trimEnd())
    .join('\n')
    .trim();
  if (!clean) return null;
  return Array.from(clean).slice(0, max).join('').trimEnd() || null;
}

async function send() {
  if (ctrl || reading || picks.length === 0) return;
  ctrl = new AbortController();
  const { signal } = ctrl;
  const bar = $('send-bar');
  const rate = new TransferRate();
  let done = 0;
  let total = 0;
  let turnAt = 0;
  const draw = () => {
    const turn = Math.ceil((turnAt - Date.now()) / 1000);
    if (total > 0) $('send-progress-text').textContent = done >= total ? 'Finishing…' : progressText(done, total, rate);
    else if (turn > 0) $('send-progress-text').textContent = `Your turn in ${turn} ${turn === 1 ? 'second' : 'seconds'}`;
    else if (turnAt > 0) $('send-progress-text').textContent = 'Starting…';
  };
  bar.removeAttribute('value');
  $('send-progress-text').textContent = 'Encrypting…';
  say('');
  show('sending');
  tell('odin-progress', 0.01);
  $('send-title').focus();
  keepAwake();
  const timer = setInterval(draw, 1000); // Shows "Waiting for the network" when nothing moves.
  try {
    const { source, manifest } = await prepare(picks, signal);
    const from = cleanSenderText($('send-from').value, 40);
    const note = cleanSenderText($('send-note').value, 300, true);
    if (from) manifest.from = from;
    if (note) manifest.note = note;
    const once = !$('send-once-row').hidden && $('send-once').checked;
    const share = await uploadShare({
      source,
      manifest,
      once,
      signal,
      onProgress(bytes, all) {
        if (total === 0) say('');
        // A resent part counts back; the bar never does.
        done = Math.max(done, bytes);
        total = all;
        rate.add(done);
        bar.value = done / total;
        tell('odin-progress', Math.max(0.01, done / total));
        draw();
      },
      onTurn(ms) {
        turnAt = Date.now() + ms;
        if (total === 0) say('Other people on this network are sending too. Yours starts by itself.');
        draw();
      },
    });
    const link = { ...share, name: manifest.name, ...(once && { once: true }) };
    kept = saveLinks([link, ...readLinks()]);
    picks = [];
    openShare(link);
    tell('odin-sent');
  } catch (e) {
    renderFiles();
    tell('odin-progress', 0);
    if (signal.aborted) say('Cancelled. Nothing was shared.');
    else say(sendError(e), true);
  } finally {
    clearInterval(timer);
    ctrl = null;
    wakeLock?.release().catch(() => {});
    $('send-title').focus();
  }
}

async function deleteSent() {
  const share = sent;
  if (!share || deleting.has(share.id) || !confirm('Delete these files now? The link and the words will stop working.')) return;
  deleting.add(share.id);
  $('send-delete').disabled = true;
  let status = 0;
  try {
    ({ status } = await xhrRequest(deleteRequest(share)).catch(() => ({ status: 0 })));
  } finally {
    deleting.delete(share.id);
    $('send-delete').disabled = sent ? deleting.has(sent.id) : false;
  }
  const deleted = status === 204 || status === 404;
  if (deleted) dropLink(share.id);
  if (sent?.id !== share.id) return renderLinks(); // Something else is on the screen by now: leave it alone.
  if (deleted) {
    reset();
    say('Deleted. The link and the words no longer work.');
    $('send-choose').focus();
  } else {
    say(status === 429 ? 'Too many tries. Wait a minute and try again.' : 'Could not delete the files. Try again in a moment.', true);
  }
}

export function setFreeMax(bytes) {
  if (!Number.isSafeInteger(bytes) || bytes <= 0) return;
  freeMax = bytes;
  $('send-max').textContent = limitText(Math.min(BROWSER_MAX, freeMax));
  if (!ctrl && !sent && picks.length) renderFiles();
}

export function setOneDownload(enabled) {
  $('send-once-row').hidden = enabled !== true;
  if (enabled !== true) $('send-once').checked = false;
}

export function startSender() {
  const input = $('send-input');
  const choose = () => input.click();
  input.addEventListener('change', () => {
    addPicks([...input.files].map(filePick));
    input.value = ''; // So the same file can be chosen again after it is removed.
  });
  const folder = $('send-folder');
  folder.addEventListener('change', () => {
    addPicks(folderPicks([...folder.files]));
    folder.value = '';
  });
  $('send-choose-folder').hidden = !('webkitdirectory' in folder);
  $('send-choose-folder').addEventListener('click', () => folder.click());
  $('send-choose').addEventListener('click', choose);
  $('send-more').addEventListener('click', choose);
  $('send-go').addEventListener('click', send);
  $('send-cancel').addEventListener('click', () => ctrl?.abort());
  $('send-copy').addEventListener('click', () => {
    if (!sent || !(Date.parse(sent.expiresAt) > Date.now())) {
      syncLinks();
      return say('This link has ended.');
    }
    copy($('send-link').value, `Link copied. It expires ${endText(sent.expiresAt)}. Tell them soon.`);
  });
  $('send-copy-words').addEventListener('click', () => copy(wordsMessage(sent.words, location.host, $('send-link').value), 'Words copied, with where to type them.'));
  $('send-share').hidden = typeof navigator.share !== 'function';
  $('send-share').addEventListener('click', () => {
    if (!sent || !(Date.parse(sent.expiresAt) > Date.now())) {
      syncLinks();
      return say('This link has ended.');
    }
    const text = `I sent you files with Odin. The link ${sent.once ? 'works for one download and ' : ''}expires ${endText(sent.expiresAt)}.`;
    navigator.share({ title: 'Files for you', text, url: $('send-link').value }).catch(() => {});
  });
  $('send-delete').addEventListener('click', deleteSent);
  $('send-forget').addEventListener('click', () => forget(sent));
  $('send-again').addEventListener('click', () => {
    if (sent && !kept && !confirm('Leave this link? This browser did not save it, so you will not be able to see it or delete the files again.')) return;
    reset();
    $('send-choose').focus();
  });

  // Files can be dropped anywhere: a near miss would otherwise make the browser leave the page to open the file.
  const hasFiles = (ev) => ev.dataTransfer?.types.includes('Files');
  addEventListener('dragover', (ev) => {
    if (!hasFiles(ev)) return;
    ev.preventDefault();
    const busy = Boolean(ctrl || reading);
    ev.dataTransfer.dropEffect = busy ? 'none' : 'copy';
    $('send').classList.toggle('over', !busy);
  });
  addEventListener('dragleave', (ev) => {
    if (ev.relatedTarget === null) $('send').classList.remove('over');
  });
  addEventListener('drop', (ev) => {
    if (!hasFiles(ev)) return;
    ev.preventDefault();
    $('send').classList.remove('over');
    if (ctrl || reading) return;
    const items = [...(ev.dataTransfer.items ?? [])].filter((i) => i.kind === 'file');
    if (items.length) addDropped(items);
    else addPicks([...(ev.dataTransfer.files ?? [])].map(filePick));
  });
  addEventListener('beforeunload', (ev) => {
    if (ctrl || (sent && !kept)) ev.preventDefault();
  });
  document.addEventListener('visibilitychange', keepAwake);
  document.addEventListener('visibilitychange', syncLinks);
  document.addEventListener('visibilitychange', () => {
    if (sent && !statusDone) pollStatus();
  });
  addEventListener('pagehide', stopExpiryTick);
  addEventListener('pageshow', syncLinks);
  addEventListener('storage', syncLinks);

  const links = readLinks();
  saveLinks(links); // Without the ones that have ended.
  renderLinks();
  const shown = links.find((v) => v.id === getShown());
  if (shown) openShare(shown);
}
