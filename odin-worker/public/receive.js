// Odin receive page. Plain ES module, no build step. The secret is read from
// location.hash, removed from the address bar, and only ever used here.
import { parseShareCode, deriveKeys, openManifest, decryptStream } from './odin-v3.js';

/** Largest file the in-memory Blob fallback saves (browsers without showSaveFilePicker). */
export const BLOB_MAX = 250 * 1024 * 1024;
const APP_URL = 'https://github.com/odinapp/odin/releases';
const SHOWN_FILES = 5;

// ---- Pure helpers (tested in src/__tests__/receive_page.test.ts) ----------

export function fromB64url(s) {
  const bin = atob(s.replace(/-/g, '+').replace(/_/g, '/'));
  return Uint8Array.from(bin, (c) => c.charCodeAt(0));
}

/** Same units as the app's formatBytes: base 1024, labelled KB/MB/GB. */
export function formatBytes(n) {
  if (!(n > 0)) return '0 B';
  const units = ['B', 'KB', 'MB', 'GB', 'TB'];
  const i = Math.min(units.length - 1, Math.floor(Math.log(n) / Math.log(1024)));
  return i === 0 ? `${n} B` : `${(n / 1024 ** i).toFixed(1)} ${units[i]}`;
}

/** A basename that is safe to save: no folders, control or bidi characters, or reserved symbols. */
export function safeName(name, zipped = false) {
  let s = String(name ?? '')
    .split(/[\\/]/)
    .pop()
    .replace(/[\u0000-\u001f\u007f‎‏‪-‮⁦-⁩]/g, '')
    .replace(/[<>:"|?*]/g, '_')
    .replace(/^[\s.]+|[\s.]+$/g, '')
    .slice(-200); // keep the extension if it is long
  if (!s) s = 'odin-download';
  if (zipped && !/\.zip$/i.test(s)) s += '.zip';
  return s;
}

/** 'picker' streams to disk, 'blob' buffers in memory, 'too-big' cannot be saved here. */
export function savePath(size, hasPicker) {
  if (hasPicker) return 'picker';
  return size <= BLOB_MAX ? 'blob' : 'too-big';
}

export function expiresIn(iso, now = Date.now()) {
  const ms = Date.parse(iso) - now;
  if (!(ms > 0)) return 'Expires soon';
  const rtf = new Intl.RelativeTimeFormat('en', { numeric: 'auto' });
  const minutes = Math.round(ms / 60000);
  if (minutes < 60) return `Expires ${rtf.format(Math.max(1, minutes), 'minute')}`;
  const hours = Math.round(ms / 3600000);
  if (hours < 48) return `Expires ${rtf.format(hours, 'hour')}`;
  return `Expires ${rtf.format(Math.round(ms / 86400000), 'day')}`;
}

/** User-facing message for a failed API response, or null when it is fine. */
export function httpError(status) {
  if (status === 404) return 'This file has expired or the link is wrong.';
  if (status === 429) return 'Too many tries, wait a minute.';
  if (status < 200 || status >= 300) return 'Something went wrong on our side. Try again in a moment.';
  return null;
}

// ---- Page ----------------------------------------------------------------

const $ = (id) => document.getElementById(id);
let share = null; // {id, info, keys, manifest}
let ctrl = null;

function setStatus(text, { error = false, link = null } = {}) {
  const el = $('status');
  el.textContent = text;
  el.className = error ? 'error' : '';
  if (link) {
    const a = document.createElement('a');
    a.href = link.href;
    a.rel = 'noopener noreferrer';
    a.textContent = link.text;
    el.append(' ', a);
  }
}

async function getJson(url) {
  let res;
  try {
    res = await fetch(url, { cache: 'no-store' });
  } catch {
    throw new Error("Couldn't reach Odin. Check your connection and try again.");
  }
  const err = httpError(res.status);
  if (err) throw new Error(err);
  return res.json();
}

async function open(code) {
  const button = $('code-form').querySelector('button');
  button.disabled = true;
  $('card').hidden = true;
  setStatus('Opening…');
  try {
    const info = await getJson(`/api/v3/files/${code.id}`);
    const keys = await deriveKeys(code.secret, fromB64url(info.salt));
    const manifest = await openManifest(keys, fromB64url(info.manifest));
    share = { id: code.id, info, keys, manifest };
    showCard();
    setStatus('');
    $('code-form').hidden = true;
    $('download').focus();
  } catch (e) {
    $('code-form').hidden = false;
    setStatus(e.message, { error: true });
  } finally {
    button.disabled = false;
  }
}

function showCard() {
  const m = share.manifest;
  const count = Number.isInteger(m.fileCount) ? m.fileCount : 1;
  $('name').textContent = safeName(m.name, m.zipped);
  $('meta').textContent = [
    `${count} ${count === 1 ? 'file' : 'files'}`,
    formatBytes(m.size),
    m.zipped ? 'saved as a .zip' : null,
  ]
    .filter(Boolean)
    .join(' · ');
  const list = $('files');
  list.replaceChildren();
  const files = m.zipped && Array.isArray(m.files) ? m.files : [];
  for (const f of files.slice(0, SHOWN_FILES)) {
    const li = document.createElement('li');
    const path = document.createElement('span');
    const size = document.createElement('span');
    path.textContent = String(f.path ?? '');
    size.textContent = formatBytes(f.size);
    li.append(path, size);
    list.append(li);
  }
  if (files.length && count > SHOWN_FILES) {
    const li = document.createElement('li');
    li.textContent = `and ${count - SHOWN_FILES} more`;
    list.append(li);
  }
  $('expiry').textContent = expiresIn(share.info.expiresAt);
  $('card').hidden = false;
}

function setProgress(done, total) {
  $('progress').value = total ? done / total : 1;
  $('progress-text').textContent = `${formatBytes(done)} of ${formatBytes(total)}`;
}

async function download() {
  const { id, info, keys, manifest } = share;
  const name = safeName(manifest.name, manifest.zipped);
  const path = savePath(manifest.size, typeof window.showSaveFilePicker === 'function');
  if (path === 'too-big') {
    setStatus(
      'This file is too big to save in this browser. Open it in Chrome on a computer or Android, or in the Odin app.',
      { error: true, link: { href: APP_URL, text: 'Get the Odin app' } },
    );
    return;
  }

  let writable = null;
  if (path === 'picker') {
    try {
      // Called before any other await so it still counts as the click's user gesture.
      const handle = await window.showSaveFilePicker({ suggestedName: name });
      writable = await handle.createWritable();
    } catch (e) {
      if (e.name !== 'AbortError') setStatus(`Couldn't save the file: ${e.message}`, { error: true });
      return;
    }
  }

  ctrl = new AbortController();
  $('download').disabled = true;
  $('progress-row').hidden = false;
  setProgress(0, manifest.size);
  setStatus('Downloading and decrypting…');
  try {
    let res;
    try {
      res = await fetch(`/api/v3/files/${id}/payload`, { cache: 'no-store', signal: ctrl.signal });
    } catch (e) {
      if (e.name === 'AbortError') throw e;
      throw new Error("Couldn't reach Odin. Check your connection and try again.");
    }
    const err = httpError(res.status);
    if (err) throw new Error(err);

    let done = 0;
    const plain = res.body
      .pipeThrough(decryptStream(keys, { ctSize: info.ctSize, plainSize: manifest.size }))
      .pipeThrough(
        new TransformStream({
          transform(chunk, c) {
            done += chunk.length;
            setProgress(done, manifest.size);
            c.enqueue(chunk);
          },
        }),
      );

    if (writable) {
      await plain.pipeTo(writable, { signal: ctrl.signal });
      setStatus(`Saved ${name}.`);
    } else {
      const parts = [];
      const reader = plain.getReader();
      for (;;) {
        const { done: end, value } = await reader.read();
        if (end) break;
        parts.push(value);
      }
      const url = URL.createObjectURL(new Blob(parts, { type: 'application/octet-stream' }));
      const a = document.createElement('a');
      a.href = url;
      a.download = name;
      document.body.append(a);
      a.click();
      a.remove();
      setTimeout(() => URL.revokeObjectURL(url), 60000);
      setStatus(`Done. ${name} is in your downloads.`);
    }
  } catch (e) {
    if (writable) await writable.abort().catch(() => {});
    if (ctrl.signal.aborted) setStatus('Download cancelled.');
    else setStatus(`Download failed. ${e.message}`, { error: true });
  } finally {
    ctrl = null;
    $('download').disabled = false;
    $('progress-row').hidden = true;
  }
}

function main() {
  let code = null;
  let problem = null;
  if (location.hash.length > 1) {
    try {
      code = parseShareCode(location.href);
    } catch (e) {
      problem = e.message;
    }
    // Keep the secret out of history, bookmarks and screenshots.
    history.replaceState(null, '', location.pathname + location.search);
  }

  $('code-form').addEventListener('submit', (ev) => {
    ev.preventDefault();
    let typed;
    try {
      typed = parseShareCode($('code').value.trim());
    } catch (e) {
      setStatus(e.message, { error: true });
      return;
    }
    $('code').value = '';
    if (location.pathname !== `/d/${typed.id}`) history.replaceState(null, '', `/d/${typed.id}`);
    open(typed);
  });
  // A new link in the same tab only changes the hash, so start over from it.
  addEventListener('hashchange', () => location.reload());
  $('download').addEventListener('click', () => download());
  $('cancel').addEventListener('click', () => ctrl?.abort());

  if (code) return open(code);
  $('code-form').hidden = false;
  if (problem) setStatus(problem, { error: true });
}

if (typeof document !== 'undefined') main();
