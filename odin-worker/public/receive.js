// Odin receive page. Plain ES module, no build step. The secret is read from
// location.hash, removed from the address bar, and only ever used here.
import { ctLen, parseShareCode, deriveKeys, openManifest, decryptStream, wordsId } from './odin-v3.js';

/** Largest file the in-memory Blob fallback saves (browsers without showSaveFilePicker). */
export const BLOB_MAX = 250 * 1024 * 1024;
const APP_URL = 'https://github.com/odinapp/odin/releases';
const SHOWN_FILES = 5;
const UNSAFE_TEXT =
  /[\u0000-\u001f\u007f-\u009f\u00ad\u034f\u061c\u115f\u1160\u17b4\u17b5\u180e\u200b-\u200f\u2028\u2029\u202a-\u202e\u2060-\u206f\u3164\ufeff\uffa0\u{e0000}-\u{e007f}]/gu;
const WINDOWS_RESERVED = /^(?:CON|PRN|AUX|NUL|COM[1-9\u00b9\u00b2\u00b3]|LPT[1-9\u00b9\u00b2\u00b3]|CONIN\$|CONOUT\$)(?:\s*\.|$)/i;
const UTF8 = new TextEncoder();

// ---- Pure helpers (tested in src/__tests__/receive_page.test.ts) ----------

/** The JSON body for POST /api/v3/reports. Empty optional fields are left out; the link only when `includeKey`. */
export function buildReport({ id, reason, details, contact, includeKey, link }) {
  const body = { id, reason };
  const d = String(details ?? '').trim().slice(0, 1000);
  const c = String(contact ?? '').trim().slice(0, 200);
  const l = String(link ?? '').trim().slice(0, 300);
  if (d) body.details = d;
  if (c) body.contact = c;
  if (includeKey && l) body.link = l;
  return body;
}

export function fromB64url(s) {
  if (typeof s !== 'string' || !/^[A-Za-z0-9_-]*={0,2}$/.test(s)) {
    throw new Error('The file metadata is invalid.');
  }
  let bin;
  try {
    bin = atob(s.replace(/-/g, '+').replace(/_/g, '/'));
  } catch {
    throw new Error('The file metadata is invalid.');
  }
  return Uint8Array.from(bin, (c) => c.charCodeAt(0));
}

export function validateFileMeta(info, manifest) {
  if (!info || typeof info !== 'object' || info.v !== 3) {
    throw new Error('The file metadata is invalid.');
  }
  if (!manifest || typeof manifest !== 'object') {
    throw new Error('The manifest is invalid.');
  }
  if (!Number.isSafeInteger(info.ctSize) || info.ctSize < 16 || !Number.isSafeInteger(manifest.size) || manifest.size < 0) {
    throw new Error('Ciphertext size does not match the manifest.');
  }
  let expectedCt;
  try {
    expectedCt = ctLen(manifest.size);
  } catch {
    throw new Error('Ciphertext size does not match the manifest.');
  }
  if (info.ctSize !== expectedCt) {
    throw new Error('Ciphertext size does not match the manifest.');
  }
}

/** Same units as the app's formatBytes: base 1024, labelled KB/MB/GB. */
export function formatBytes(n) {
  if (!Number.isFinite(n) || !(n > 0)) return '0 B';
  const units = ['B', 'KB', 'MB', 'GB', 'TB'];
  const i = Math.max(0, Math.min(units.length - 1, Math.floor(Math.log(n) / Math.log(1024))));
  return i === 0 ? `${n} B` : `${(n / 1024 ** i).toFixed(1)} ${units[i]}`;
}

export function sanitizeDisplayText(value) {
  return String(value ?? '').replace(UNSAFE_TEXT, '');
}

function utf8Len(cp) {
  if (cp <= 0x7f) return 1;
  if (cp <= 0x7ff) return 2;
  if (cp <= 0xffff) return 3;
  return 4;
}

function tailUtf8(s, maxBytes) {
  if (UTF8.encode(s).length <= maxBytes) return s;
  const chars = Array.from(s);
  let bytes = 0;
  let i = chars.length;
  while (i > 0) {
    const len = utf8Len(chars[i - 1].codePointAt(0));
    if (bytes + len > maxBytes) break;
    bytes += len;
    i--;
  }
  return chars.slice(i).join('');
}

function neutralizeReserved(s, maxBytes) {
  if (!WINDOWS_RESERVED.test(s)) return s;
  return UTF8.encode(s).length < maxBytes ? `_${s}` : `_${tailUtf8(s, maxBytes - 1)}`;
}

/** A basename that is safe to save: no folders, control or bidi characters, or reserved symbols. */
export function safeName(name, zipped = false) {
  const budget = zipped ? 196 : 200;
  let s = sanitizeDisplayText(
    String(name ?? '')
      .split(/[\\/]+/)
      .filter(Boolean)
      .pop() ?? '',
  )
    .replace(/[<>:"|?*]/g, '_')
    .replace(/^[\s.]+|[\s.]+$/g, '');
  if (WINDOWS_RESERVED.test(s)) s = `_${s}`;
  s = tailUtf8(s, budget).replace(/^[\s.]+|[\s.]+$/g, '');
  s = neutralizeReserved(s, budget);
  if (!s || s === '.' || s === '..') s = 'odin-download';
  if (zipped && !/\.zip$/i.test(s)) s += '.zip';
  return s;
}

/**
 * 'picker' streams to disk, 'blob' buffers in memory, 'too-big' cannot be saved here.
 * @param {number} size
 * @param {boolean} hasPicker
 * @param {number} [ctSize]
 */
export function savePath(size, hasPicker, ctSize) {
  if (!Number.isSafeInteger(size) || size < 0) {
    throw new Error('Ciphertext size does not match the manifest.');
  }
  let expectedCt;
  try {
    expectedCt = ctLen(size);
  } catch {
    throw new Error('Ciphertext size does not match the manifest.');
  }
  if (ctSize !== undefined && (!Number.isSafeInteger(ctSize) || ctSize !== expectedCt)) {
    throw new Error('Ciphertext size does not match the manifest.');
  }
  if (hasPicker) return 'picker';
  return size <= BLOB_MAX && (ctSize ?? expectedCt) <= ctLen(BLOB_MAX) ? 'blob' : 'too-big';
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
let activeBlobUrl = null;
let activeBlobTimer = null;
let shareLink = null; // full link with the key. The address bar is stripped of it on load, so it is kept here for reports.

function revokeActiveBlob() {
  if (activeBlobTimer !== null) {
    clearTimeout(activeBlobTimer);
    activeBlobTimer = null;
  }
  if (activeBlobUrl !== null) {
    URL.revokeObjectURL(activeBlobUrl);
    activeBlobUrl = null;
  }
}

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
  share = null;
  shareLink = null;
  const form = $('code-form');
  const button = form.querySelector('button');
  button.disabled = true;
  form.setAttribute('aria-busy', 'true');
  $('card').hidden = true;
  $('report-form').hidden = true;
  $('report-open').hidden = false;
  $('report-open').setAttribute('aria-expanded', 'false');
  setStatus('Opening…');
  try {
    if (code.id === null) {
      // Words code: the id comes from the words (Argon2id, about a second).
      setStatus('Unlocking…');
      code = { id: await wordsId(code.secret), secret: code.secret };
    }
    const info = await getJson(`/api/v3/files/${code.id}`);
    if (!info || typeof info !== 'object' || info.v !== 3) {
      throw new Error('The file metadata is invalid.');
    }
    const keys = await deriveKeys(code.secret, fromB64url(info.salt));
    const manifest = await openManifest(keys, fromB64url(info.manifest));
    validateFileMeta(info, manifest);
    share = { id: code.id, info, keys, manifest };
    shareLink = code.secret.includes('-')
      ? `${location.origin}/d/#${code.secret}`
      : `${location.origin}/d/${code.id}#${code.secret}`;
    showCard();
    setStatus('');
    $('code').removeAttribute('aria-invalid');
    form.hidden = true;
    $('download').focus();
  } catch (e) {
    form.hidden = false;
    $('code').setAttribute('aria-invalid', 'true');
    setStatus(e.message, { error: true });
  } finally {
    form.removeAttribute('aria-busy');
    button.disabled = false;
  }
}

function showCard() {
  const m = share.manifest;
  const count = Number.isInteger(m.fileCount) && m.fileCount > 0 ? m.fileCount : 1;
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
  let shown = 0;
  for (const f of files.slice(0, SHOWN_FILES)) {
    if (!f || typeof f !== 'object') continue;
    const li = document.createElement('li');
    const path = document.createElement('span');
    const size = document.createElement('span');
    path.textContent = sanitizeDisplayText(f.path);
    size.textContent = formatBytes(f.size);
    li.append(path, size);
    list.append(li);
    shown++;
  }
  if (shown > 0 && count > shown) {
    const li = document.createElement('li');
    li.textContent = `and ${count - shown} more`;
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
  if (!share || $('download').disabled) return;
  $('download').disabled = true;
  $('card').setAttribute('aria-busy', 'true');

  try {
    const { id, info, keys, manifest } = share;
    const name = safeName(manifest.name, manifest.zipped);
    let path;
    try {
      path = savePath(manifest.size, typeof window.showSaveFilePicker === 'function', info.ctSize);
    } catch (e) {
      setStatus(`Download failed. ${e.message}`, { error: true });
      return;
    }
    if (path === 'too-big') {
      setStatus(
        'This file is too big to save in this browser. Open it in Chrome on a computer or Android, or in the Odin app.',
        { error: true, link: { href: APP_URL, text: 'Get the Odin app' } },
      );
      return;
    }

    let writable = null;
    if (path === 'picker') {
      let handle = null;
      try {
        // Called before any other await so it still counts as the click's user gesture.
        handle = await window.showSaveFilePicker({ suggestedName: name });
      } catch (e) {
        if (e?.name === 'AbortError') return;
        if (e?.name === 'SecurityError' && manifest.size <= BLOB_MAX && info.ctSize <= ctLen(BLOB_MAX)) {
          handle = null;
        } else {
          setStatus(`Couldn't save the file: ${e?.message ?? e}`, { error: true });
          return;
        }
      }
      if (handle) {
        try {
          writable = await handle.createWritable();
        } catch (e) {
          setStatus(`Couldn't save the file: ${e?.message ?? e}`, { error: true });
          return;
        }
      }
    }

    revokeActiveBlob();
    ctrl = new AbortController();
    $('progress-row').hidden = false;
    setProgress(0, manifest.size);
    setStatus('Downloading and decrypting…');
    let res = null;
    try {
      try {
        res = await fetch(`/api/v3/files/${id}/payload`, { cache: 'no-store', signal: ctrl.signal });
      } catch (e) {
        if (e.name === 'AbortError') throw e;
        throw new Error("Couldn't reach Odin. Check your connection and try again.");
      }
      const err = httpError(res.status);
      if (err) {
        await res.body?.cancel().catch(() => {});
        throw new Error(err);
      }
      if (!res.body) throw new Error('The download stream is unavailable.');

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
        revokeActiveBlob();
        const blob = new Blob(parts, { type: 'application/octet-stream' });
        parts.length = 0;
        const url = URL.createObjectURL(blob);
        activeBlobUrl = url;
        const a = document.createElement('a');
        a.href = url;
        a.download = name;
        document.body.append(a);
        a.click();
        a.remove();
        activeBlobTimer = setTimeout(revokeActiveBlob, 60000);
        setStatus(`Done. ${name} is in your downloads.`);
      }
    } catch (e) {
      const aborted = ctrl.signal.aborted;
      if (!aborted) ctrl.abort();
      await res?.body?.cancel().catch(() => {});
      if (writable) await writable.abort().catch(() => {});
      if (aborted) setStatus('Download cancelled.');
      else setStatus(`Download failed. ${e.message}`, { error: true });
    }
  } finally {
    ctrl = null;
    const returnFocus = $('progress-row').contains(document.activeElement);
    $('progress-row').hidden = true;
    $('card').removeAttribute('aria-busy');
    $('download').disabled = false;
    if (returnFocus) $('download').focus();
  }
}

function setReportOpen(open) {
  $('report-form').hidden = !open;
  $('report-open').hidden = open;
  $('report-open').setAttribute('aria-expanded', String(open));
  if (open) $('report-reason').focus();
  else $('report-open').focus();
}

async function sendReport(ev) {
  ev.preventDefault();
  const send = $('report-send');
  if (!share || send.disabled || send.hidden) return;
  const status = $('report-status');
  send.disabled = true;
  status.className = '';
  status.textContent = 'Sending…';
  try {
    const res = await fetch('/api/v3/reports', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify(
        buildReport({
          id: share.id,
          reason: $('report-reason').value,
          details: $('report-details').value,
          contact: $('report-contact').value,
          includeKey: $('report-key').checked,
          link: shareLink,
        }),
      ),
    });
    if (res.status === 202) {
      $('report-form').reset();
      status.textContent = 'Thanks. Your report was sent.';
      send.hidden = true;
      $('report-cancel').textContent = 'Close';
    } else if (res.status === 429) {
      throw new Error('Too many requests. Try again in a minute.');
    } else if (res.status === 404) {
      throw new Error('This file is no longer available.');
    } else {
      throw new Error("Couldn't send the report. Try again.");
    }
  } catch (e) {
    status.className = 'error';
    status.textContent = e instanceof TypeError ? "Couldn't reach Odin. Check your connection and try again." : e.message;
  } finally {
    send.disabled = false;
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

  $('code').addEventListener('input', () => $('code').removeAttribute('aria-invalid'));
  $('code-form').addEventListener('submit', (ev) => {
    ev.preventDefault();
    let typed;
    try {
      typed = parseShareCode($('code').value.trim());
    } catch (e) {
      $('code').setAttribute('aria-invalid', 'true');
      setStatus(e.message, { error: true });
      return;
    }
    $('code').removeAttribute('aria-invalid');
    $('code').value = '';
    const path = `/d/${typed.id ?? ''}`;
    if (location.pathname !== path) history.replaceState(null, '', path);
    open(typed);
  });
  // A new link in the same tab only changes the hash, so start over from it.
  addEventListener('hashchange', () => location.reload());
  addEventListener('pagehide', revokeActiveBlob);
  $('download').addEventListener('click', () => download());
  $('cancel').addEventListener('click', () => ctrl?.abort());
  $('report-open').addEventListener('click', () => {
    $('report-status').textContent = '';
    $('report-send').hidden = false;
    $('report-cancel').textContent = 'Cancel';
    setReportOpen(true);
  });
  $('report-cancel').addEventListener('click', () => setReportOpen(false));
  $('report-form').addEventListener('submit', sendReport);

  if (code) return open(code);
  $('code-form').hidden = false;
  if (problem) setStatus(problem, { error: true });
}

if (typeof document !== 'undefined') main();
