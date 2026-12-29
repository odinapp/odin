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

/** The most this page sends. The app sends up to the free limit in /api/v3/config. */
export const BROWSER_MAX = 100 * 1024 * 1024;
/** Same as maxShareEntries in upload_preparation.dart. */
export const MAX_FILES = 10000;
const PARALLEL_PARTS = 3;
const MAX_TRIES = 6;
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

/**
 * "a.txt", then "a (1).txt" when the name is taken. Same as _uniqueName in upload_preparation.dart.
 * A "\" or "/" in a name becomes "_": receivers read both as a folder, so "a\" is lost and "..\a" stops the unpacking.
 */
export function uniqueNames(names) {
  const used = new Set();
  return names.map((raw) => {
    const base = raw.replace(/[\\/]/g, '_');
    const dot = base.lastIndexOf('.');
    const cut = dot > 0 ? dot : base.length;
    let name = base;
    for (let i = 1; used.has(name); i++) name = `${base.slice(0, cut)} (${i})${base.slice(cut)}`;
    used.add(name);
    return name;
  });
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

/** Bytes that will be sent for these files: the file itself, or the size of the zip that zipFiles makes. */
export function sendSize(files) {
  if (files.length === 1) return files[0].size;
  const names = uniqueNames(files.map((f) => f.name));
  return files.reduce((n, f, i) => n + f.size + 76 + 2 * UTF8.encode(names[i]).length, 22);
}

/**
 * An uncompressed zip as a Blob that points at the files, so nothing is copied into memory. Same layout as
 * virtual_zip.dart, without zip64: this page sends far less than 4 GB.
 */
export async function zipFiles(files, names, signal) {
  const parts = [];
  const directory = [];
  let offset = 0;
  for (const [i, file] of files.entries()) {
    let crc = 0;
    for (let at = 0; at < file.size; at += PART_SIZE) {
      signal?.throwIfAborted();
      crc = crc32(new Uint8Array(await file.slice(at, at + PART_SIZE).arrayBuffer()), crc);
    }
    const name = UTF8.encode(names[i]);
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
  end.setUint16(8, files.length, true);
  end.setUint16(10, files.length, true);
  end.setUint32(12, directorySize, true);
  end.setUint32(16, offset, true);
  return new Blob([...parts, ...directory, end.buffer]);
}

/** What to encrypt and the manifest that describes it, as prepareVirtualSource in upload_preparation.dart. */
export async function prepare(files, signal) {
  const names = uniqueNames(files.map((f) => f.name));
  const zipped = files.length > 1;
  const source = zipped ? await zipFiles(files, names, signal) : files[0];
  return {
    source,
    manifest: {
      name: zipped ? 'Odin files.zip' : names[0],
      size: source.size,
      zipped,
      fileCount: files.length,
      files: files.map((f, i) => ({ path: names[i], size: f.size })),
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
      resolve({ status: xhr.status, json, retryAfter: Number(xhr.getResponseHeader('Retry-After')) || 0 });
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
 * A cancelled or failed upload is deleted from the server. `request` and `sleep` are replaced in tests.
 * @param {{
 *   source: Blob, manifest: Record<string, any>, once?: boolean, signal?: AbortSignal, onProgress?: (done: number, total: number) => void,
 *   request?: (r: any) => Promise<any>, sleep?: (ms: number, signal?: AbortSignal) => Promise<void>,
 * }} options
 * @returns {Promise<{ id: string, words: string, ownerSecret: string, expiresAt: string }>}
 */
export async function uploadShare({ source, manifest, once = false, signal, onProgress, request = xhrRequest, sleep = wait }) {
  const stop = new AbortController(); // The user cancelling, or one part failing for good, stops every request.
  const cancel = () => stop.abort(signal.reason);
  signal?.throwIfAborted();
  signal?.addEventListener('abort', cancel);

  async function call(options, maxWaitS = 60) {
    for (let attempt = 1; ; attempt++) {
      let res = null;
      try {
        res = await request({ ...options, signal: stop.signal });
      } catch (e) {
        if (stop.signal.aborted) throw e;
      }
      if (res && res.status >= 200 && res.status < 300 && res.json) return res.json;
      // An unreadable 2xx is a broken reply from something in between: ask again.
      const retry = !res || res.status === 429 || res.status >= 500 || res.status < 300;
      const after = res?.retryAfter ?? 0;
      if (!retry || attempt >= MAX_TRIES || after > maxWaitS) throw sendFailure(res);
      await sleep(Math.max(after * 1000, 1000 * 2 ** (attempt - 1) * (0.5 + Math.random() / 2)), stop.signal);
    }
  }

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
        10, // Someone is waiting for the first byte: say "wait a minute" rather than hang for one.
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
  const limit = `This page sends up to ${formatBytes(max).replace('.0 ', ' ')}.`;
  return size <= freeMax ? `${limit} The free app can send these.` : limit;
}

// ---- Page ------------------------------------------------------------------

const $ = (id) => document.getElementById(id);
const STORE_KEY = 'odin-sent'; // The last share, for this tab only, so a reload doesn't lose the words.

let files = [];
let freeMax = Infinity;
let ctrl = null; // Set while sending.
let sent = null;
let wakeLock = null;
let statusTimer = null;
let statusDone = false;
const STATUS_POLL_MS = 20_000;

function stopStatusPoll() {
  if (statusTimer !== null) clearInterval(statusTimer);
  statusTimer = null;
}

function statusText(data, once) {
  if (typeof data?.opened !== 'boolean') return null;
  if (data.downloaded === true) return once ? 'Downloaded. The link has stopped working.' : 'Downloaded';
  return data.opened ? 'Opened, not downloaded yet' : 'Not opened yet';
}

async function pollStatus() {
  const share = sent;
  if (!share?.id || !share?.ownerSecret || statusDone) return stopStatusPoll();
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

function store(value) {
  try {
    if (value) sessionStorage.setItem(STORE_KEY, JSON.stringify(value));
    else sessionStorage.removeItem(STORE_KEY);
  } catch {}
}

function restore() {
  try {
    const v = JSON.parse(sessionStorage.getItem(STORE_KEY) ?? 'null');
    return v && typeof v.words === 'string' && Date.parse(v.expiresAt) > Date.now() ? v : null;
  } catch {
    return null;
  }
}

function renderFiles() {
  if (files.length === 0) return show('pick');
  const rows = files.slice(0, SHOWN_FILES).map((file, i) => {
    const li = document.createElement('li');
    const name = document.createElement('span');
    const size = document.createElement('span');
    const remove = document.createElement('button');
    name.textContent = sanitizeDisplayText(file.name);
    size.textContent = formatBytes(file.size);
    remove.type = 'button';
    remove.className = 'link';
    remove.textContent = 'Remove';
    remove.setAttribute('aria-label', `Remove ${name.textContent}`);
    remove.addEventListener('click', () => {
      files.splice(i, 1);
      say('');
      renderFiles();
      (files.length ? $('send-title') : $('send-choose')).focus();
    });
    li.append(name, size, remove);
    return li;
  });
  if (files.length > SHOWN_FILES) {
    const li = document.createElement('li');
    li.textContent = `and ${files.length - SHOWN_FILES} more`;
    rows.push(li);
  }
  $('send-list').replaceChildren(...rows);
  const size = sendSize(files);
  $('send-total').textContent = `${files.length === 1 ? '1 file' : `${files.length} files`}, ${formatBytes(size)}`;
  const problem = files.length > MAX_FILES ? 'That is more than 10,000 files. Send them in smaller groups.' : tooBig(size, freeMax);
  $('send-over').hidden = problem === null;
  $('send-over-text').textContent = problem ?? '';
  $('send-go').disabled = problem !== null;
  show('ready');
}

function addFiles(list) {
  if (ctrl || list.length === 0) return;
  if (sent) return say('Choose “Send more files” first. This link is only kept here until then.');
  files.push(...list);
  say('');
  renderFiles();
  tell('odin-files', fileKinds(list));
  $('send-title').focus();
}

function reset() {
  sent = null;
  files = [];
  $('send-note').value = '';
  $('send-once').checked = false;
  store(null);
  say('');
  show('pick');
  tell('odin-progress', 0);
}

function showDone() {
  $('send-words').replaceChildren(
    ...sent.words.split('-').map((w) => {
      const li = document.createElement('li');
      li.textContent = w;
      return li;
    }),
  );
  $('send-link').value = `${location.origin}/d/#${sent.words}`;
  const until = new Intl.DateTimeFormat('en', { weekday: 'long', hour: 'numeric', minute: '2-digit' });
  $('send-expiry').textContent = `They work ${sent.once ? 'for one download, ' : ''}until ${until.format(new Date(sent.expiresAt))}.`;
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
  try {
    navigator.clipboard.writeText(text).then(() => say(done), failed);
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
  if (ctrl || files.length === 0) return;
  ctrl = new AbortController();
  const { signal } = ctrl;
  const bar = $('send-bar');
  const rate = new TransferRate();
  let done = 0;
  let total = 0;
  const draw = () => {
    if (total > 0) $('send-progress-text').textContent = done >= total ? 'Finishing…' : progressText(done, total, rate);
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
    const { source, manifest } = await prepare(files, signal);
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
        // A resent part counts back; the bar never does.
        done = Math.max(done, bytes);
        total = all;
        rate.add(done);
        bar.value = done / total;
        tell('odin-progress', Math.max(0.01, done / total));
        draw();
      },
    });
    sent = once ? { ...share, once: true } : share;
    files = [];
    store(sent);
    showDone();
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
  if (!share || !confirm('Delete these files now? The link and the words will stop working.')) return;
  $('send-delete').disabled = true;
  const { status } = await xhrRequest(deleteRequest(share)).catch(() => ({ status: 0 }));
  $('send-delete').disabled = false;
  if (sent !== share) return; // "Send more files" was chosen while this ran: leave the new files alone.
  if (status === 204 || status === 404) {
    reset();
    say('Deleted. The link and the words no longer work.');
    $('send-choose').focus();
  } else {
    say(status === 429 ? 'Too many tries. Wait a minute and try again.' : 'Could not delete the files. Try again in a moment.', true);
  }
}

export function setFreeMax(bytes) {
  if (!Number.isSafeInteger(bytes)) return;
  freeMax = bytes;
  $('send-max').textContent = formatBytes(Math.min(BROWSER_MAX, freeMax)).replace('.0 ', ' ');
  if (!ctrl && !sent && files.length) renderFiles();
}

export function setOneDownload(enabled) {
  $('send-once-row').hidden = enabled !== true;
  if (enabled !== true) $('send-once').checked = false;
}

export function startSender() {
  const input = $('send-input');
  const choose = () => input.click();
  input.addEventListener('change', () => {
    addFiles([...input.files]);
    input.value = ''; // So the same file can be chosen again after it is removed.
  });
  $('send-choose').addEventListener('click', choose);
  $('send-more').addEventListener('click', choose);
  $('send-go').addEventListener('click', send);
  $('send-cancel').addEventListener('click', () => ctrl?.abort());
  $('send-copy').addEventListener('click', () => copy($('send-link').value, 'Link copied.'));
  $('send-copy-words').addEventListener('click', () => copy(sent.words.replaceAll('-', ' '), 'Words copied.'));
  $('send-share').hidden = typeof navigator.share !== 'function';
  $('send-share').addEventListener('click', () => {
    navigator.share({ title: 'Files for you', url: $('send-link').value }).catch(() => {});
  });
  $('send-delete').addEventListener('click', deleteSent);
  $('send-again').addEventListener('click', () => {
    reset();
    $('send-choose').focus();
  });

  // Files can be dropped anywhere: a near miss would otherwise make the browser leave the page to open the file.
  const hasFiles = (ev) => ev.dataTransfer?.types.includes('Files');
  addEventListener('dragover', (ev) => {
    if (!hasFiles(ev)) return;
    ev.preventDefault();
    ev.dataTransfer.dropEffect = ctrl ? 'none' : 'copy';
    $('send').classList.toggle('over', !ctrl);
  });
  addEventListener('dragleave', (ev) => {
    if (ev.relatedTarget === null) $('send').classList.remove('over');
  });
  addEventListener('drop', (ev) => {
    if (!hasFiles(ev)) return;
    ev.preventDefault();
    $('send').classList.remove('over');
    if (ctrl) return;
    const items = [...ev.dataTransfer.items].filter((i) => i.kind === 'file');
    const isFolder = (i) => i.webkitGetAsEntry?.()?.isDirectory;
    const plain = items.filter((i) => !isFolder(i)).map((i) => i.getAsFile()).filter(Boolean);
    addFiles(plain);
    if (items.some(isFolder)) say('Folders can’t be sent from this page. Choose the files inside, or zip the folder first.', true);
  });
  addEventListener('beforeunload', (ev) => {
    if (ctrl) ev.preventDefault();
  });
  document.addEventListener('visibilitychange', () => {
    keepAwake();
    if (sent && !statusDone && document.visibilityState === 'visible') pollStatus();
  });
  // A page kept open, or brought back by the back button, must not show a share that has ended.
  addEventListener('pageshow', () => {
    if (sent && !(Date.parse(sent.expiresAt) > Date.now())) reset();
  });

  sent = restore();
  if (sent) showDone();
}
