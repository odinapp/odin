// Odin receive page. Plain ES module, no build step. The secret is read from location.hash and only ever
// used here. It stays in the address bar, so that copying, bookmarking or "open in browser" keeps the link whole.
import {
  CHUNK_CT,
  CHUNK_PT,
  PARALLEL_MIN_BYTES,
  PARALLEL_STREAMS,
  V4_PART_SIZE,
  buildStoreZipBlob,
  codeWordsIn,
  ctLen,
  decryptStream,
  deriveKeys,
  deriveOprfKeys,
  errorCode,
  fetchExtentFile,
  fetchPayload,
  fetchV4AllBytes,
  isWordsSecret,
  openManifest,
  parseShareCode,
  planRanges,
  rangeMatches,
  streamV4PlainToWriter,
  wordsId,
  wordsRoot,
} from './odin-v3.js';
import { TransferRate, formatBytes, progressText, sanitizeDisplayText } from './format.js';
import { oprfBlind, oprfFinalize } from './oprf.js';

/** Largest file the in-memory Blob fallback saves (no showSaveFilePicker and no OPFS). */
export const BLOB_MAX = 250 * 1024 * 1024;
/** iOS Safari closes tabs that use a lot of memory, so the Blob fallback is smaller there. */
export const BLOB_MAX_IOS = 100 * 1024 * 1024;
/** Room left over on top of the file before an OPFS save starts. */
export const OPFS_MARGIN = 32 * 1024 * 1024;
export const APP_STORE = 'https://apps.apple.com/app/id6761715226';
export const PLAY_STORE = 'https://play.google.com/store/apps/details?id=com.odin.odin';
export const MISSING_SECRET =
  'This link is missing the part after the # that unlocks the file. Ask the sender to send the whole link again, then paste it in the box above.';
/** Languages in receive-text.js. Everything else gets English. */
export const LANGUAGES = ['es', 'hi', 'fr', 'pt', 'id'];
/** The name the app and the front page give to a zip of several files. */
const PLAIN_ZIP_NAME = 'Odin files.zip';
const SHOWN_FILES = 5;
const SHOWN_PHOTOS = 60;
const THUMB_PX = 320;
const MAX_ZIP_DIR_BYTES = 16 * 1024 * 1024;
const MAX_ZIP_ENTRIES = 10_000;
/** What a phone keeps in its photo library. No SVG: it can hold scripts. */
const MEDIA_TYPES = {
  jpg: 'image/jpeg',
  jpeg: 'image/jpeg',
  png: 'image/png',
  gif: 'image/gif',
  webp: 'image/webp',
  avif: 'image/avif',
  heic: 'image/heic',
  heif: 'image/heif',
  mp4: 'video/mp4',
  m4v: 'video/mp4',
  mov: 'video/quicktime',
};
const WINDOWS_RESERVED = /^(?:CON|PRN|AUX|NUL|COM[1-9\u00b9\u00b2\u00b3]|LPT[1-9\u00b9\u00b2\u00b3]|CONIN\$|CONOUT\$)(?:\s*\.|$)/i;
const UTF8 = new TextEncoder();
const UTF8_DECODE = new TextDecoder();

// ---- Language ------------------------------------------------------------

let lang = 'en';
let texts = {}; // English text to `lang`, from receive-text.js. Empty for English.

/** The first of the browser's languages this page has. */
export function pickLanguage(wanted) {
  for (const tag of wanted ?? []) {
    const base = String(tag).toLowerCase().split('-')[0];
    if (base === 'en' || LANGUAGES.includes(base)) return base;
  }
  return 'en';
}

export function setLanguage(code, table = {}) {
  lang = code;
  texts = table;
}

/** `english` in the page's language, with {name} filled in from `vars`. */
export function t(english, vars = {}) {
  const text = Object.prototype.hasOwnProperty.call(texts, english) ? texts[english] : english;
  return text.replace(/\{(\w+)\}/g, (all, k) => {
    if (!Object.prototype.hasOwnProperty.call(vars, k)) return all;
    return Array.isArray(vars[k]) ? vars[k].join(` ${t('or')} `) : (vars[k] ?? all);
  });
}

/** The message of an error that may come from odin-v3.js, which only knows English. */
const explain = (e) => (e.user ? e.message : e.text ? t(e.text, e.vars) : t(e.message));

/** progressText (shared with the front page) writes English; this translates its parts. */
export function translateProgress(line) {
  return line
    .split(' · ')
    .map((part) => {
      const of = /^(.+) of (.+)$/.exec(part);
      if (of) return t('{done} of {total}', { done: of[1], total: of[2] });
      const left = /^about (.+) left$/.exec(part);
      return left ? t('about {time} left', { time: left[1] }) : t(part);
    })
    .join(' · ');
}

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

function toB64url(bytes) {
  let bin = '';
  for (let i = 0; i < bytes.length; i++) bin += String.fromCharCode(bytes[i]);
  return btoa(bin).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
}

async function evaluateShareOprf(id, secret) {
  const { blindScalar, blinded } = await oprfBlind(secret);
  const body = JSON.stringify({ blinded: toB64url(blinded) });
  const res = await fetch(`/api/v4/shares/${id}/oprf`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body,
    cache: 'no-store',
  });
  if (res.status === 429) {
    throw userError(t('This file could not be opened. Ask the sender to send it again.'));
  }
  if (!res.ok) {
    const err = new Error(`HTTP ${res.status}`);
    err.status = res.status;
    throw err;
  }
  const data = await res.json();
  if (!data || typeof data.evaluated !== 'string') {
    throw userError(t('This file could not be opened. Ask the sender to send it again.'));
  }
  return oprfFinalize(secret, blindScalar, fromB64url(data.evaluated));
}

export function validateFileMeta(info, manifest) {
  if (!info || typeof info !== 'object' || (info.v !== 3 && info.v !== 4)) {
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
  if (info.v === 4) {
    const pSize = info.partSize ?? V4_PART_SIZE;
    if (!Number.isSafeInteger(pSize) || pSize <= 0 || pSize % CHUNK_CT !== 0) {
      throw new Error('The file metadata is invalid.');
    }
    const expectedParts = Math.max(1, Math.ceil(info.ctSize / pSize));
    if (info.partCount !== undefined && info.partCount !== expectedParts) {
      throw new Error('The file metadata is invalid.');
    }
    if (info.layout === 'extent') {
      if (!Array.isArray(manifest.files) || manifest.files.length === 0) {
        throw new Error('The manifest is invalid.');
      }
      if (manifest.fileCount !== undefined && manifest.files.length !== manifest.fileCount) {
        throw new Error('The manifest is incomplete.');
      }
      let expectedOffset = 0;
      for (const f of manifest.files) {
        if (
          !f ||
          typeof f !== 'object' ||
          typeof f.path !== 'string' ||
          !Number.isSafeInteger(f.size) ||
          f.size < 0 ||
          !Number.isSafeInteger(f.offset) ||
          f.offset !== expectedOffset
        ) {
          throw new Error('The manifest is invalid.');
        }
        expectedOffset += f.size;
      }
      if (expectedOffset !== manifest.size) {
        throw new Error('The manifest is invalid.');
      }
    }
  }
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

const mediaType = (name) => MEDIA_TYPES[/\.(\w+)$/.exec(String(name ?? ''))?.[1].toLowerCase()];

const fileCount = (m) => (Number.isInteger(m.fileCount) && m.fileCount > 0 ? m.fileCount : 1);

/** Whether the manifest lists nothing but photos and videos. */
export function onlyMedia(m) {
  if (!m.zipped) return mediaType(m.name) !== undefined;
  return Array.isArray(m.files) && m.files.length === fileCount(m) && m.files.every((f) => mediaType(f?.path));
}

/** "3 photos", "1 file". */
function countText(m) {
  const n = fileCount(m);
  if (n === 1) return t('1 file');
  const photos = m.zipped && onlyMedia(m) && m.files.every((f) => mediaType(f.path).startsWith('image/'));
  return photos ? t('{n} photos', { n }) : t('{n} files', { n });
}

/** The name to save under. A zip that only has the stock name gets its contents and the date: "3 photos 2026-12-29.zip". */
export function saveName(m, now = new Date()) {
  if (!m.zipped || m.name !== PLAIN_ZIP_NAME) return safeName(m.name, m.zipped);
  const date = [now.getFullYear(), now.getMonth() + 1, now.getDate()].map((n) => String(n).padStart(2, '0')).join('-');
  return safeName(`${countText(m)} ${date}.zip`, true);
}

function uniqueSafeName(raw, used) {
  const base = safeName(raw);
  if (!used.has(base)) {
    used.add(base);
    return base;
  }
  const dot = base.lastIndexOf('.');
  const stem = dot > 0 ? base.slice(0, dot) : base;
  const ext = dot > 0 ? base.slice(dot) : '';
  for (let i = 1; ; i++) {
    const suffix = ` (${i})${ext}`;
    const suffixBytes = UTF8.encode(suffix).length;
    const head = tailUtf8(stem, Math.max(1, 200 - suffixBytes));
    const candidate = safeName(`${head}${suffix}`);
    if (!used.has(candidate)) {
      used.add(candidate);
      return candidate;
    }
  }
}

/**
 * The photos and videos in a zip made by Odin, as files that point into `zip`, so nothing is copied into memory.
 * Note: stored entries only, and no zip64 (a zip over 4 GB). Such a zip gives [] and is saved whole.
 */
export async function zipMedia(zip) {
  if (!zip || !Number.isSafeInteger(zip.size) || zip.size < 22) return [];
  const view = async (from, to) => new DataView(await zip.slice(from, to).arrayBuffer());
  const tailStart = Math.max(0, zip.size - 65557);
  const tail = await view(tailStart, zip.size);
  let end = tail.byteLength - 22;
  while (
    end >= 0 &&
    (tail.getUint32(end, true) !== 0x06054b50 || end + 22 + tail.getUint16(end + 20, true) !== tail.byteLength)
  ) {
    end--;
  }
  if (end < 0) return [];
  const diskNum = tail.getUint16(end + 4, true);
  const dirDisk = tail.getUint16(end + 6, true);
  const totalEntries = tail.getUint16(end + 10, true);
  const dirSize = tail.getUint32(end + 12, true);
  const dirAt = tail.getUint32(end + 16, true);
  const eocdAt = tailStart + end;
  if (
    diskNum !== 0 ||
    dirDisk !== 0 ||
    totalEntries === 0xffff ||
    totalEntries > MAX_ZIP_ENTRIES ||
    dirSize === 0 ||
    dirSize === 0xffffffff ||
    dirAt === 0xffffffff ||
    dirSize > MAX_ZIP_DIR_BYTES ||
    dirAt + dirSize > eocdAt
  ) {
    return [];
  }
  const dir = await view(dirAt, dirAt + dirSize);
  const out = [];
  const usedNames = new Set();
  let entries = 0;
  let totalBytes = 0;
  for (let at = 0; at + 46 <= dir.byteLength && dir.getUint32(at, true) === 0x02014b50; ) {
    if (++entries > MAX_ZIP_ENTRIES) return [];
    const flags = dir.getUint16(at + 8, true);
    const stored = dir.getUint16(at + 10, true) === 0;
    const compSize = dir.getUint32(at + 20, true);
    const size = dir.getUint32(at + 24, true);
    const nameLen = dir.getUint16(at + 28, true);
    const headerAt = dir.getUint32(at + 42, true);
    const next = at + 46 + nameLen + dir.getUint16(at + 30, true) + dir.getUint16(at + 32, true);
    if (next > dir.byteLength) return [];
    const rawName = UTF8_DECODE.decode(new Uint8Array(dir.buffer, dir.byteOffset + at + 46, nameLen));
    at = next;
    if ((flags & 0x0001) !== 0 || !stored || rawName.endsWith('/') || rawName.endsWith('\\')) continue;
    if (compSize !== size || size === 0xffffffff || headerAt === 0xffffffff || headerAt + 30 > dirAt) continue;
    const type = mediaType(safeName(rawName));
    if (!type) continue;
    const header = await view(headerAt, headerAt + 30);
    if (header.byteLength < 30 || header.getUint32(0, true) !== 0x04034b50) continue;
    const from = headerAt + 30 + header.getUint16(26, true) + header.getUint16(28, true);
    if (from + size > dirAt) continue;
    totalBytes += size;
    if (totalBytes > dirAt) return [];
    out.push(new File([zip.slice(from, from + size)], uniqueSafeName(rawName, usedNames), { type }));
  }
  return out;
}

/**
 * How this browser saves the file, decided before the Download tap:
 * 'picker' streams to a file the user picks (desktop Chrome and Edge), 'opfs' decrypts to the
 * Origin Private File System in a worker (see save-worker.js), 'blob' buffers in memory,
 * 'no-space' has OPFS but not enough free space, 'too-big' cannot save it here.
 * @param {number} size
 * @param {{picker?: boolean, opfs?: boolean, free?: number, blobMax?: number}} caps
 * @param {number} [ctSize]
 */
export function savePath(size, { picker = false, opfs = false, free = Infinity, blobMax = BLOB_MAX } = {}, ctSize) {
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
  if (picker) return 'picker';
  if (opfs && size + OPFS_MARGIN <= free) return 'opfs';
  if (size <= blobMax) return 'blob';
  return opfs ? 'no-space' : 'too-big';
}

/** 'ios', 'android' or 'desktop'. iPadOS reports a Mac user agent, so touch points tell them apart. */
export function platformOf(ua, touchPoints = 0) {
  if (/iPhone|iPad|iPod/.test(ua) || (/Macintosh/.test(ua) && touchPoints > 1)) return 'ios';
  if (/Android/.test(ua)) return 'android';
  return 'desktop';
}

/** In-app browsers (Instagram, Facebook, WhatsApp, Gmail, Telegram, LinkedIn and others) often can't save downloads. */
export function isInAppBrowser(ua) {
  return /Instagram|FBAN|FBAV|FB_IAB|FBIOS|WhatsApp|Gmail|GSA\/|Telegram|LinkedInApp|Line\/|Snapchat|Twitter|; wv\)/i.test(ua);
}

/**
 * Links for "Open in the Odin app" and "Get the Odin app".
 *
 * Android: an intent: URL that names the app's package. Chrome won't hand a link to an app when it
 * points at the same site as the page you are on, so a plain https link would just reload this page.
 * An intent: URL always goes to the app (its /d/ App Link filter takes the https data, #secret
 * included), and Chrome opens the Play Store via browser_fallback_url when the app isn't installed.
 *
 * iOS: there is no custom URL scheme, so this is the https universal link in a new tab. iOS ignores
 * universal links to the same domain as the current page, so Safari would just open the page again:
 * no button there. It works where the page counts as another site (in-app browsers, Chrome).
 */
export function appLinks(link, platform, ua = '') {
  if (platform === 'android') {
    const u = new URL(link);
    const fallback = encodeURIComponent(PLAY_STORE);
    return {
      open: `intent://${u.host}${u.pathname}${u.hash}#Intent;scheme=https;package=com.odin.odin;S.browser_fallback_url=${fallback};end`,
      store: PLAY_STORE,
    };
  }
  if (platform === 'ios') {
    const safari = !isInAppBrowser(ua) && !/CriOS|FxiOS|EdgiOS|OPT\//.test(ua);
    return { open: safari ? null : link, store: APP_STORE };
  }
  return { open: null, store: null };
}

/**
 * Finds the share link or code inside pasted text, such as a whole chat message.
 * "%23" counts as "#". Words are found as five code words in a row. Anything else is returned
 * unchanged so parseShareCode can say what is wrong with it.
 */
export function extractShareInput(text) {
  const t = String(text ?? '')
    .replace(/%23/gi, '#')
    .trim();
  const link = /\S*\/d\/\S*/i.exec(t);
  if (link) return link[0];
  const v3 = /\b[0-9A-Za-z]{8}(?:[-\s][0-9A-Za-z]{4}){5}\b/.exec(t);
  if (v3) return v3[0];
  return codeWordsIn(t)?.join(' ') ?? t;
}

/** An error whose message is already written for people. */
export function userError(message, extra = {}) {
  return Object.assign(new Error(message), { user: true }, extra);
}

/** Plain words for a failed download. Browser and decrypter messages are never shown as they are. */
export function downloadError(e) {
  const message = String(e?.message ?? '');
  if (e?.user) return message;
  if (e?.status) return httpError(e.status, e.code) ?? httpError(500);
  if (e?.name === 'QuotaExceededError') return t("There isn't enough free space on this device to save this file.");
  if (/failed authentication|truncated|Trailing bytes/.test(message)) {
    return t('This file looks damaged or incomplete. Ask the sender to send it again.');
  }
  if (e?.name === 'TypeError' || e?.name === 'NetworkError' || /network|load failed|reach Odin/i.test(message)) {
    return t('The connection dropped. Keep this page open and tap Download to try again.');
  }
  return t('Something went wrong. Tap Download to try again.');
}

export function expiresIn(iso, now = Date.now()) {
  const ms = Date.parse(iso) - now;
  if (!(ms > 0)) return t('Expires soon');
  const rtf = new Intl.RelativeTimeFormat(lang, { numeric: 'auto' });
  const minutes = Math.round(ms / 60000);
  const hours = Math.round(ms / 3600000);
  let when = rtf.format(Math.round(ms / 86400000), 'day');
  if (minutes < 60) when = rtf.format(Math.max(1, minutes), 'minute');
  else if (hours < 48) when = rtf.format(hours, 'hour');
  return t('Expires {when}', { when });
}

/** Sender-typed name and note from a manifest, cleaned and capped. Matches senderText in file_info.dart. */
export function senderDetails(manifest) {
  const fromRaw = typeof manifest?.from === 'string' ? sanitizeDisplayText(manifest.from).trim() : '';
  const from = fromRaw ? Array.from(fromRaw).slice(0, 100).join('').trimEnd() || null : null;
  const noteRaw =
    typeof manifest?.note === 'string'
      ? manifest.note
          .split(/\r\n|\r|\n/)
          .map((line) => sanitizeDisplayText(line).trimEnd())
          .join('\n')
          .trim()
      : '';
  const note = noteRaw ? Array.from(noteRaw).slice(0, 1000).join('').trimEnd() || null : null;
  return { from, note };
}

/** User-facing message for a failed API response, or null when it is fine. */
export function httpError(status, code) {
  if (status === 404 && code === 'used') return t('This link was for one download, and it has been used. Ask the sender to send the files again.');
  if (status === 429 && code === 'in_use') {
    return t('Someone is already downloading these files. This link works for one download. If they stop, you can try again in about 2 minutes.');
  }
  if (status === 404) return t('This link has ended, or the files were deleted. Ask the sender to send them again.');
  if (status === 429) return t('Too many tries, wait a minute.');
  if (status < 200 || status >= 300) return t('Something went wrong on our side. Try again in a moment.');
  return null;
}

/**
 * What to say when the server has no files for a code. Words may be misheard, also in a link: the front page turns
 * typed words into one.
 */
export function notFound(secret, raw, code) {
  if (code === 'used') return httpError(404, code);
  if (!isWordsSecret(secret)) {
    if (/\/d\//i.test(raw ?? '')) return httpError(404);
    return t('Nothing was found for this code. Check it with the sender first. If it is right, the link has ended: ask them to send the files again.');
  }
  return t(
    'Nothing was found for the words “{words}”. Read them back to the sender first. If all 5 are right, the link has ended: ask them to send the files again.',
    { words: secret.replaceAll('-', ' ') },
  );
}

// ---- Page ----------------------------------------------------------------

const $ = (id) => document.getElementById(id);
const UA = typeof navigator === 'undefined' ? '' : navigator.userAgent;
const PLATFORM = typeof navigator === 'undefined' ? 'desktop' : platformOf(UA, navigator.maxTouchPoints);
const IN_APP = isInAppBrowser(UA);
const OPFS_PREFIX = 'odin-dl-';

let share = null; // {id, info, keys, manifest, path}
let shareLink = null; // full link with the key, for Copy link, the app buttons and reports
let ctrl = null;
let activeUrl = null; // object URL of the last saved file, kept for "Save again"
let activeOpfs = null; // OPFS name of the last saved file
let wakeLock = null;
let opfsProbe = null;
/** Tells a one-download link that this tab is still the same downloader, also after a reload. */
function downloadToken(id, make = false) {
  const key = `odin-once-${id}`;
  let token = null;
  try {
    token = sessionStorage.getItem(key);
  } catch {}
  if (token || !make) return token;
  token = Array.from(crypto.getRandomValues(new Uint8Array(32)), (b) => b.toString(16).padStart(2, '0')).join('');
  try {
    sessionStorage.setItem(key, token);
  } catch {}
  return token;
}

let photos = []; // Photos and videos of the last saved share, as Files.
let savedGen = 0; // Incremented on releaseSaved so in-flight Save-all loops stop.
let savingAll = false;
const photoUrls = new Map(); // Object URL -> revoke timer, cleared on releaseSaved.

async function removeOpfs(name) {
  try {
    const dir = await navigator.storage.getDirectory();
    await dir.removeEntry(name);
  } catch {}
}

/** Best effort: delete saved files left from earlier visits. Files in use by another tab are locked and stay. */
async function cleanupOpfs() {
  try {
    const dir = await navigator.storage.getDirectory();
    for await (const [name, handle] of dir.entries()) {
      if (!name.startsWith(OPFS_PREFIX) || handle.kind !== 'file') continue;
      const file = await handle.getFile();
      if (Date.now() - file.lastModified > 3600000) await dir.removeEntry(name).catch(() => {});
    }
  } catch {}
}

function releaseSaved() {
  savedGen++;
  if (activeUrl !== null) URL.revokeObjectURL(activeUrl);
  activeUrl = null;
  for (const [url, timer] of photoUrls) {
    clearTimeout(timer);
    URL.revokeObjectURL(url);
  }
  photoUrls.clear();
  if (activeOpfs !== null) removeOpfs(activeOpfs);
  activeOpfs = null;
  photos = [];
  savingAll = false;
  if (typeof document === 'undefined') return;
  $('photos').hidden = true;
  $('photos-save').hidden = true;
  $('photos-save').disabled = false;
  $('photos-more').hidden = true;
  $('photos-zip').hidden = true;
  $('photos-zip').removeAttribute('href');
  $('photos-zip').removeAttribute('download');
  $('photo-list').replaceChildren();
}

function setStatus(text, { error = false, link = null } = {}) {
  const el = $('status');
  el.textContent = text;
  el.className = error ? 'error' : '';
  if (link) {
    const a = document.createElement('a');
    a.href = link.href;
    if (link.download) a.download = link.download;
    a.rel = 'noopener noreferrer';
    a.textContent = link.text;
    el.append(' ', a);
  }
}

async function getJson(url, token) {
  let res;
  try {
    res = await fetch(url, {
      cache: 'no-store',
      ...(token && { headers: { 'X-Odin-Download': token } }),
    });
  } catch {
    throw userError(t("Couldn't reach Odin. Check your connection and try again."), { retry: true });
  }
  if (!res.ok) {
    const code = await errorCode(res);
    throw userError(httpError(res.status, code), { retry: res.status !== 404, status: res.status, code });
  }
  return res.json();
}

/** Checks once whether save-worker.js can write to OPFS in this browser. */
function probeOpfs() {
  opfsProbe ??= new Promise((resolve) => {
    if (typeof Worker !== 'function' || !navigator.storage?.getDirectory) return resolve(false);
    let w;
    try {
      w = new Worker('/save-worker.js', { type: 'module' });
    } catch {
      return resolve(false);
    }
    const end = (ok) => {
      clearTimeout(timer);
      w.terminate();
      resolve(ok);
    };
    const timer = setTimeout(() => end(false), 3000);
    w.onmessage = (e) => end(e.data?.ready === true);
    w.onerror = (e) => {
      e.preventDefault();
      end(false);
    };
    w.postMessage({ probe: true });
  });
  return opfsProbe;
}

/** A phone keeps photos in its photo library, so there they are saved one by one instead of as a .zip in Files. */
const savesPhotos = (m) => (PLATFORM === 'ios' || (PLATFORM === 'android' && m.zipped)) && onlyMedia(m);

const hasPicker = () => typeof window.showSaveFilePicker === 'function';

async function saveCaps(picker) {
  const blobMax = PLATFORM === 'ios' ? BLOB_MAX_IOS : BLOB_MAX;
  if (picker) return { picker, blobMax };
  const opfs = await probeOpfs();
  let free = Infinity; // Safari before 17 has no estimate(); a full disk then fails during the write.
  if (opfs) {
    try {
      const { quota, usage } = await navigator.storage.estimate();
      if (Number.isFinite(quota)) free = quota - (usage ?? 0);
    } catch {}
  }
  return { opfs, free, blobMax };
}

async function open(code, raw) {
  ctrl?.abort();
  releaseSaved();
  selectiveCtrl?.abort();
  share = null;
  shareLink = null;
  const form = $('code-form');
  const button = form.querySelector('button');
  button.disabled = true;
  form.setAttribute('aria-busy', 'true');
  $('card').hidden = true;
  $('retry').hidden = true;
  $('report-form').hidden = true;
  $('report-open').hidden = false;
  $('report-open').setAttribute('aria-expanded', 'false');
  setStatus(t('Opening…'));
  try {
    if (code.id === null) {
      // Words code: the id comes from the words (Argon2id, about a second).
      setStatus(t('Unlocking…'));
      code = { id: await wordsId(code.secret), secret: code.secret };
    }
    const info = await getJson(`/api/v3/files/${code.id}`, downloadToken(code.id));
    if (!info || typeof info !== 'object' || (info.v !== 3 && info.v !== 4)) {
      throw userError(t('This file could not be opened. Ask the sender to send it again.'));
    }
    const saltBytes = fromB64url(info.salt);
    const keys =
      info.v === 4 && info.oprf === true
        ? await deriveOprfKeys(await evaluateShareOprf(code.id, code.secret), saltBytes)
        : await deriveKeys(code.secret, saltBytes);
    const manifest = await openManifest(keys, fromB64url(info.manifest));
    validateFileMeta(info, manifest);
    const v4ExtentMulti =
      info.v === 4 &&
      info.layout === 'extent' &&
      Array.isArray(manifest.files) &&
      manifest.files.length > 1 &&
      manifest.files.every((f) => Number.isSafeInteger(f?.offset));
    let path = savePath(manifest.size, await saveCaps(hasPicker() && !savesPhotos(manifest)), info.ctSize);
    if (info.v === 4) {
      // Multi-file v4 "Save all" builds an in-memory STORE zip; single-file v4 streams to disk
      // via the File System Access picker when available and otherwise buffers in memory (no OPFS),
      // so cap all non-picker and multi-file v4 downloads at blobMax to avoid tab OOMs.
      const blobMax = PLATFORM === 'ios' ? BLOB_MAX_IOS : BLOB_MAX;
      if (v4ExtentMulti) {
        path = manifest.size <= blobMax ? (hasPicker() ? 'picker' : 'blob') : 'too-big';
      } else if (hasPicker() && !savesPhotos(manifest)) {
        path = 'picker';
      } else if (path === 'opfs' || manifest.size > blobMax) {
        path = manifest.size <= blobMax ? 'blob' : 'too-big';
      }
    } else if (hasPicker() && (path === 'too-big' || path === 'no-space')) {
      path = 'picker';
    }
    const token = info.once === true ? downloadToken(code.id, true) : null;
    share = { id: code.id, info, keys, manifest, path, token };
    const where = `${isWordsSecret(code.secret) ? '/d/' : `/d/${code.id}`}#${code.secret}`;
    shareLink = location.origin + where;
    history.replaceState(null, '', where); // Typed codes too: from here on the address is the whole link.
    showCard();
    setStatus('');
    $('code').removeAttribute('aria-invalid');
    $('code').value = '';
    form.hidden = true;
    $('download').focus();
  } catch (e) {
    form.hidden = false;
    $('code').value = e.status === 404 && isWordsSecret(code.secret) ? code.secret.replaceAll('-', ' ') : (raw ?? '');
    $('code').setAttribute('aria-invalid', 'true');
    setStatus(e.status === 404 ? notFound(code.secret, raw, e.code) : explain(e), { error: true });
    if (e.retry) {
      $('retry').hidden = false;
      $('retry').onclick = () => open(code, raw);
    }
  } finally {
    form.removeAttribute('aria-busy');
    button.disabled = false;
  }
}

function showSender(manifest) {
  const { from, note } = senderDetails(manifest);
  const shown = from !== null || note !== null;
  $('sender').hidden = !shown;
  $('sender-from').hidden = from === null;
  $('sender-from').textContent = from === null ? '' : t('From {from}', { from });
  $('sender-note').hidden = note === null;
  $('sender-note').textContent = note ?? '';
  if (from && note) $('sender-disclaimer').textContent = t('The sender typed this name and note.');
  else if (from) $('sender-disclaimer').textContent = t('The sender typed this name.');
  else if (note) $('sender-disclaimer').textContent = t('The sender typed this note.');
  else $('sender-disclaimer').textContent = '';
}

function isV4Extent(s) {
  return Boolean(
    s?.info?.v === 4 &&
      s.info.layout === 'extent' &&
      Array.isArray(s.manifest?.files) &&
      s.manifest.files.length > 1 &&
      s.manifest.files.every((f) => Number.isSafeInteger(f?.offset)),
  );
}

let selectiveCtrl = null;

async function saveSingleExtentFile(file, btn) {
  if (!share || btn.disabled) return;
  const maxBlob = PLATFORM === 'ios' ? BLOB_MAX_IOS : BLOB_MAX;
  if (file.size > maxBlob) {
    setStatus(
      t("This browser can't save a file this big. Copy the link and open it in Chrome or Edge."),
      { error: true },
    );
    return;
  }
  btn.disabled = true;
  const orig = btn.textContent;
  btn.textContent = t('Opening…');
  selectiveCtrl?.abort();
  const sCtrl = new AbortController();
  selectiveCtrl = sCtrl;
  const targetShare = share;
  try {
    const bytes = await fetchExtentFile(targetShare.id, targetShare.keys, targetShare.info, targetShare.manifest, file, {
      token: targetShare.token,
      signal: sCtrl.signal,
    });
    if (sCtrl.signal.aborted || share !== targetShare) return;
    const name = safeName(file.path);
    const blob = new Blob([bytes], { type: mediaType(name) || 'application/octet-stream' });
    releaseSaved();
    offerFile(blob, name);
    setStatus(t('Saved {name}.', { name }));
  } catch (e) {
    if (!sCtrl.signal.aborted) {
      setStatus(`${t('Download failed.')} ${downloadError(e)}`, { error: true });
    }
  } finally {
    if (selectiveCtrl === sCtrl) selectiveCtrl = null;
    btn.textContent = orig;
    btn.disabled = false;
  }
}

function showCard() {
  const m = share.manifest;
  const count = fileCount(m);
  const extentMulti = isV4Extent(share);
  const apart = m.zipped && savesPhotos(m);
  $('name').textContent = apart ? countText(m) : extentMulti ? safeName(m.name, false) : saveName(m);
  showSender(m);
  $('meta').textContent = [
    apart ? null : countText(m),
    formatBytes(m.size),
    m.zipped && !apart && !extentMulti ? t('saved as a .zip') : null,
  ]
    .filter(Boolean)
    .join(' · ');
  const list = $('files');
  list.replaceChildren();
  list.hidden = false;
  const files = (m.zipped || extentMulti) && Array.isArray(m.files) ? m.files : [];
  const selective = extentMulti && share.info.once !== true;
  list.classList.toggle('scrollable', selective && files.length > SHOWN_FILES);
  const visibleFiles = selective ? files : files.slice(0, SHOWN_FILES);
  let shown = 0;
  for (const f of visibleFiles) {
    if (!f || typeof f !== 'object') continue;
    const li = document.createElement('li');
    const path = document.createElement('span');
    const size = document.createElement('span');
    path.textContent = sanitizeDisplayText(f.path);
    size.textContent = formatBytes(f.size);
    if (selective) {
      const actions = document.createElement('span');
      actions.className = 'file-actions';
      const saveBtn = document.createElement('button');
      saveBtn.type = 'button';
      saveBtn.className = 'file-save';
      saveBtn.textContent = t('Save');
      saveBtn.setAttribute('aria-label', `${t('Save')} ${sanitizeDisplayText(f.path)}`);
      saveBtn.addEventListener('click', () => saveSingleExtentFile(f, saveBtn));
      actions.append(size, saveBtn);
      li.append(path, actions);
    } else {
      li.append(path, size);
    }
    list.append(li);
    shown++;
  }
  if (shown > 0 && count > shown) {
    const li = document.createElement('li');
    li.textContent = t('and {n} more', { n: count - shown });
    list.append(li);
  }
  $('expiry').textContent = expiresIn(share.info.expiresAt);
  $('once-note').hidden = share.info.once !== true;

  // Say what this browser can do before the tap, not after.
  const blocked = share.path === 'too-big' || share.path === 'no-space';
  let note = null;
  if (share.path === 'no-space') {
    note = t("There isn't enough free space on this device for this file ({size}). Free up some space, or open it in the Odin app.", {
      size: formatBytes(m.size),
    });
  } else if (share.path === 'too-big') {
    note =
      PLATFORM === 'desktop'
        ? t("This browser can't save a file this big. Copy the link and open it in Chrome or Edge.")
        : t("This tab can't save a file this big. If it is a private tab, open the link in a normal tab. You can also open it in the Odin app or on a computer.");
  }
  if (IN_APP) {
    const tip = t("Downloads often don't work inside other apps. Open this page in {browser}: tap the menu and choose to open it in your browser, or copy the link.", {
      browser: PLATFORM === 'ios' ? 'Safari' : 'Chrome',
    });
    note = note ? `${note} ${tip}` : tip;
  }
  $('note').textContent = note ?? '';
  $('note').hidden = note === null;
  $('download').hidden = blocked;
  $('download').textContent = extentMulti ? t('Save all') : t('Download');

  const links = appLinks(shareLink, PLATFORM, navigator.userAgent);
  $('open-app').hidden = links.open === null;
  $('get-app').hidden = links.store === null;
  if (links.open) $('open-app').href = links.open;
  if (links.store) $('get-app').href = links.store;
  $('copy-link').textContent = PLATFORM === 'desktop' ? t('Copy link') : t('Copy link to open on a computer');
  $('link-out').hidden = true;
  $('invite').hidden = true;
  $('invite-app').hidden = links.store === null;
  if (links.store) $('invite-app').href = links.store;
  $('card').hidden = false;
}

/** Copies the share link. Must run inside the tap, or browsers refuse the clipboard. */
function copyLink(announce) {
  const done = () => announce && setStatus(t('Link copied.'));
  const failed = () => {
    if (!announce) return;
    const out = $('link-out');
    out.value = shareLink;
    out.hidden = false;
    out.focus();
    out.select();
    setStatus(t("Couldn't copy. Copy the link from the box above."));
  };
  try {
    navigator.clipboard.writeText(shareLink).then(done, failed);
  } catch {
    failed();
  }
}

async function keepAwake(on) {
  try {
    if (!on) {
      const lock = wakeLock;
      wakeLock = null;
      await lock?.release();
    } else if (!wakeLock && document.visibilityState === 'visible' && navigator.wakeLock) {
      wakeLock = await navigator.wakeLock.request('screen');
    }
  } catch {
    wakeLock = null;
  }
}

function warnOnLeave(e) {
  e.preventDefault();
  e.returnValue = '';
}

/** Decrypts into OPFS in save-worker.js and returns the finished file (disk-backed, not in memory). */
async function saveToOpfs({ id, info, keys, manifest, token }, onProgress, signal) {
  const name = `${OPFS_PREFIX}${Date.now()}-${Math.random().toString(36).slice(2)}`;
  const w = new Worker('/save-worker.js', { type: 'module' });
  try {
    await new Promise((resolve, reject) => {
      signal.addEventListener('abort', () => reject(new DOMException('Cancelled', 'AbortError')), { once: true });
      w.onmessage = ({ data }) => {
        if (data.done !== undefined) onProgress(data.done);
        else if (data.saved) resolve();
        else reject(Object.assign(new Error(data.error), { name: data.name, status: data.status, code: data.code }));
      };
      w.onerror = (e) => {
        e.preventDefault();
        reject(userError(t("This browser couldn't start the download. Reload the page and try again.")));
      };
      w.postMessage({ id, key: keys.payload, ctSize: info.ctSize, plainSize: manifest.size, file: name, token });
    });
    w.terminate();
    activeOpfs = name;
    const dir = await navigator.storage.getDirectory();
    return await (await dir.getFileHandle(name)).getFile();
  } catch (e) {
    w.terminate();
    // The worker's file lock goes away with the worker; give it a moment before deleting.
    setTimeout(() => removeOpfs(name), 500);
    throw e;
  }
}

const PROGRESS_MS = 60;
const MAX_SEQUENTIAL_BUFFER_CHUNKS = 24;

function makeProgress(onProgress, plainSize) {
  let done = 0;
  let lastAt = -Infinity;
  let lastReported = -1;
  return {
    add(n) {
      done += n;
      const now = typeof performance !== 'undefined' ? performance.now() : Date.now();
      if (now - lastAt >= PROGRESS_MS || done >= plainSize) {
        if (done !== lastReported) {
          lastAt = now;
          lastReported = done;
          onProgress(done);
        }
      }
    },
    flush() {
      if (done !== lastReported) {
        lastReported = done;
        onProgress(done);
      }
    },
  };
}

async function fetchRanges(id, ranges, ctSize, signal, token) {
  const localCtrl = new AbortController();
  const onAbort = () => localCtrl.abort(signal.reason);
  if (signal?.aborted) localCtrl.abort(signal.reason);
  else signal?.addEventListener('abort', onAbort, { once: true });
  const cleanup = () => signal?.removeEventListener('abort', onAbort);

  let failure = null; // The first one. It cancels the other ranges, which then fail too.
  const settled = await Promise.allSettled(
    ranges.map((range) =>
      fetchPayload(id, ctSize, { range, signal: localCtrl.signal, token }).catch((e) => {
        failure ??= e;
        localCtrl.abort();
        throw e;
      }),
    ),
  );
  if (failure) {
    cleanup();
    await Promise.all(settled.map((s) => (s.status === 'fulfilled' ? s.value.body?.cancel().catch(() => {}) : null)));
    throw failure;
  }
  const responses = settled.map((s) => s.value);
  if (responses.every((res, idx) => rangeMatches(res, ranges[idx], ctSize))) return { responses, localCtrl, cleanup };
  const whole = responses[0].status === 200;
  await Promise.all(responses.slice(whole ? 1 : 0).map((res) => res.body.cancel().catch(() => {})));
  return { fallback: whole ? responses[0] : null, cleanup };
}

async function pipeSingleDecrypted({ id, info, keys, manifest, token }, onProgress, signal, sink, initialRes = null) {
  const res = initialRes ?? (await fetchPayload(id, info.ctSize, { signal, token }));
  const progress = makeProgress(onProgress, manifest.size);
  try {
    await res.body
      .pipeThrough(decryptStream(keys, { ctSize: info.ctSize, plainSize: manifest.size }))
      .pipeThrough(
        new TransformStream({
          transform(chunk, c) {
            progress.add(chunk.length);
            c.enqueue(chunk);
          },
        }),
      )
      .pipeTo(sink, { signal });
    progress.flush();
  } catch (e) {
    await res.body.cancel().catch(() => {});
    throw e;
  }
}

/** Fetches and decrypts in this page, keeping every chunk in memory. */
export async function saveToBlob(s, onProgress, signal) {
  if (s.info.ctSize >= PARALLEL_MIN_BYTES) {
    const ranges = planRanges(s.info.ctSize, s.manifest.size, PARALLEL_STREAMS);
    const fetched = await fetchRanges(s.id, ranges, s.info.ctSize, signal, s.token);
    if ('fallback' in fetched) {
      const parts = [];
      try {
        await pipeSingleDecrypted(s, onProgress, signal, new WritableStream({ write: (c) => void parts.push(c) }), fetched.fallback);
      } finally {
        fetched.cleanup();
      }
      if (typeof document !== 'undefined') setStatus(t('Preparing your file…'));
      return new Blob(parts, { type: 'application/octet-stream' });
    }
    const { responses, localCtrl, cleanup } = fetched;
    const totalChunks = Math.max(1, Math.ceil(s.manifest.size / CHUNK_PT));
    const parts = new Array(totalChunks);
    const progress = makeProgress(onProgress, s.manifest.size);
    try {
      await Promise.all(
        ranges.map((r, idx) => {
          let chunkIdx = r.startChunk;
          return responses[idx].body
            .pipeThrough(
              decryptStream(s.keys, {
                ctSize: s.info.ctSize,
                plainSize: s.manifest.size,
                startChunk: r.startChunk,
                endChunk: r.endChunk,
              }),
            )
            .pipeTo(
              new WritableStream({
                write(chunk) {
                  parts[chunkIdx++] = chunk;
                  progress.add(chunk.byteLength);
                },
              }),
              { signal: localCtrl.signal },
            );
        }),
      );
      progress.flush();
      if (typeof document !== 'undefined') setStatus(t('Preparing your file…'));
      return new Blob(parts, { type: 'application/octet-stream' });
    } catch (e) {
      localCtrl.abort();
      await Promise.all(responses.map((res) => res.body?.cancel().catch(() => {})));
      throw e;
    } finally {
      cleanup();
    }
  }
  const parts = [];
  await pipeSingleDecrypted(s, onProgress, signal, new WritableStream({ write: (c) => void parts.push(c) }));
  if (typeof document !== 'undefined') setStatus(t('Preparing your file…'));
  return new Blob(parts, { type: 'application/octet-stream' });
}

export async function pipeDecrypted(s, onProgress, signal, sink) {
  if (s.info.ctSize < PARALLEL_MIN_BYTES) {
    return pipeSingleDecrypted(s, onProgress, signal, sink);
  }
  const ranges = planRanges(s.info.ctSize, s.manifest.size, PARALLEL_STREAMS);
  const fetched = await fetchRanges(s.id, ranges, s.info.ctSize, signal, s.token);
  if ('fallback' in fetched) {
    try {
      return await pipeSingleDecrypted(s, onProgress, signal, sink, fetched.fallback);
    } finally {
      fetched.cleanup();
    }
  }
  const { responses, localCtrl, cleanup } = fetched;
  const progress = makeProgress(onProgress, s.manifest.size);
  const writer = sink.getWriter();
  const canSeek = typeof sink.seek === 'function';
  try {
    if (canSeek) {
      // FileSystemWritableFileStream supports positioned writes directly into the swap file,
      // unlocking full 4-way concurrency with O(1) RAM even on 5 GiB downloads.
      let writeChain = Promise.resolve();
      const writeAt = (chunk, position) => {
        const job = writeChain.then(async () => {
          if (localCtrl.signal.aborted) return;
          await writer.write({ type: 'write', position, data: chunk });
          progress.add(chunk.byteLength);
        });
        writeChain = job.catch(() => {});
        return job;
      };
      await Promise.all(
        ranges.map((r, idx) => {
          let offset = r.plainOffset;
          return responses[idx].body
            .pipeThrough(
              decryptStream(s.keys, {
                ctSize: s.info.ctSize,
                plainSize: s.manifest.size,
                startChunk: r.startChunk,
                endChunk: r.endChunk,
              }),
            )
            .pipeTo(
              new WritableStream({
                write(chunk) {
                  const at = offset;
                  offset += chunk.byteLength;
                  return writeAt(chunk, at);
                },
              }),
              { signal: localCtrl.signal },
            );
        }),
      );
      await writeChain;
    } else {
      // Generic WritableStream: flush chunks in strict sequential order with a bounded buffer.
      const buffer = new Map();
      let nextToWrite = 0;
      let draining = false;
      let drainError = null;
      let waiters = [];
      let flushPromise = Promise.resolve();

      const wakeWaiters = () => {
        if (waiters.length === 0) return;
        const list = waiters;
        waiters = [];
        for (const fn of list) fn();
      };

      const startDrain = () => {
        if (draining) return;
        draining = true;
        flushPromise = (async () => {
          try {
            while (!localCtrl.signal.aborted && buffer.has(nextToWrite)) {
              const chunk = buffer.get(nextToWrite);
              buffer.delete(nextToWrite);
              nextToWrite++;
              wakeWaiters();
              await writer.write(chunk);
              progress.add(chunk.byteLength);
            }
          } catch (e) {
            drainError = e;
            localCtrl.abort();
            wakeWaiters();
          } finally {
            draining = false;
          }
        })();
      };

      localCtrl.signal.addEventListener('abort', wakeWaiters, { once: true });

      await Promise.all(
        ranges.map((r, idx) => {
          let chunkIdx = r.startChunk;
          return responses[idx].body
            .pipeThrough(
              decryptStream(s.keys, {
                ctSize: s.info.ctSize,
                plainSize: s.manifest.size,
                startChunk: r.startChunk,
                endChunk: r.endChunk,
              }),
            )
            .pipeTo(
              new WritableStream({
                async write(chunk) {
                  const myIdx = chunkIdx++;
                  while (
                    !localCtrl.signal.aborted &&
                    !drainError &&
                    myIdx !== nextToWrite &&
                    buffer.size >= MAX_SEQUENTIAL_BUFFER_CHUNKS
                  ) {
                    await new Promise((resolve) => waiters.push(resolve));
                  }
                  if (drainError) throw drainError;
                  if (localCtrl.signal.aborted) throw new DOMException('Cancelled', 'AbortError');
                  buffer.set(myIdx, chunk);
                  startDrain();
                },
              }),
              { signal: localCtrl.signal },
            );
        }),
      );
      while (!drainError && (draining || buffer.has(nextToWrite))) {
        startDrain();
        await flushPromise;
      }
      if (drainError) throw drainError;
    }
    progress.flush();
    await writer.close();
  } catch (e) {
    localCtrl.abort();
    await Promise.all(responses.map((res) => res.body?.cancel().catch(() => {})));
    await writer.abort(e).catch(() => {});
    throw e;
  } finally {
    writer.releaseLock();
    cleanup();
  }
}

/** Must run inside a tap, or soon after one. */
function clickDownload(href, name) {
  const a = document.createElement('a');
  a.href = href;
  a.download = name;
  document.body.append(a);
  a.click();
  a.remove();
}

/** Hands a finished file to the browser's download, and keeps a "Save again" link in case nothing happened. */
function offerFile(file, name) {
  activeUrl = URL.createObjectURL(file);
  clickDownload(activeUrl, name);
  setStatus(t('Your browser should ask to save {name}. Nothing happened?', { name }), {
    link: { href: activeUrl, download: name, text: t('Save again') },
  });
}

function markReceived(s, wentToPicker) {
  if (s.info.once && !wentToPicker) return;
  try {
    fetch(`/api/v3/files/${s.id}/received`, {
      method: 'POST',
      keepalive: true,
      ...(s.token && { headers: { 'X-Odin-Download': s.token } }),
    }).catch(() => {});
  } catch {}
}

/** The iPhone share sheet is the only way from a web page into Photos. A download there lands in Files. */
function sharesTo(files) {
  if (PLATFORM !== 'ios' || !files.length) return false;
  try {
    return navigator.canShare?.({ files }) === true;
  } catch {
    return false;
  }
}

async function savePhotos(files, all = false) {
  if (!files.length) return;
  if (all && savingAll) return;
  if (sharesTo(files)) {
    try {
      await navigator.share({ files });
    } catch (e) {
      if (e?.name !== 'AbortError') setStatus(t("Couldn't save. Try again."), { error: true });
    }
    return;
  }
  const gen = savedGen;
  if (all) {
    savingAll = true;
    $('photos-save').disabled = true;
  }
  try {
    for (let i = 0; i < files.length; i++) {
      if (gen !== savedGen) return;
      const file = files[i];
      const url = URL.createObjectURL(file);
      clickDownload(url, file.name);
      const timer = setTimeout(() => {
        photoUrls.delete(url);
        URL.revokeObjectURL(url);
      }, 60_000);
      photoUrls.set(url, timer);
      if (i + 1 < files.length) await new Promise((resolve) => setTimeout(resolve, 400)); // Browsers drop downloads that start together.
    }
  } finally {
    if (all && gen === savedGen) {
      savingAll = false;
      $('photos-save').disabled = false;
    }
  }
}

/** Draws the middle square of a photo. Throws for videos and for types this browser can't read. */
async function drawThumb(canvas, file) {
  const image = await createImageBitmap(file);
  try {
    const side = Math.min(image.width, image.height);
    if (!(side > 0)) throw new Error('empty');
    canvas.width = canvas.height = THUMB_PX;
    const ctx = canvas.getContext('2d');
    if (!ctx) throw new Error('no context');
    ctx.drawImage(image, (image.width - side) / 2, (image.height - side) / 2, side, side, 0, 0, THUMB_PX, THUMB_PX);
  } finally {
    image.close();
  }
}

async function showPhotos(files) {
  photos = files;
  $('photos').hidden = files.length === 0;
  $('photos-save').hidden = files.length < 2 || PLATFORM === 'desktop' || (PLATFORM === 'ios' && !sharesTo(files));
  const tiles = files.slice(0, SHOWN_PHOTOS).map((file) => {
    const li = document.createElement('li');
    const canvas = document.createElement('canvas');
    const name = document.createElement('span');
    const save = document.createElement('button');
    canvas.hidden = true;
    canvas.setAttribute('role', 'img');
    canvas.setAttribute('aria-label', file.name);
    name.textContent = file.name;
    save.type = 'button';
    save.className = 'button';
    save.textContent = t('Save');
    save.setAttribute('aria-label', `${t('Save')} ${file.name}`);
    save.addEventListener('click', () => savePhotos([file]));
    li.append(canvas, name, save);
    return { li, canvas, name, file };
  });
  $('photo-list').replaceChildren(...tiles.map(({ li }) => li));
  $('photos-more').hidden = files.length <= SHOWN_PHOTOS;
  $('photos-more').textContent = t('and {n} more', { n: files.length - SHOWN_PHOTOS });
  // One at a time: a full-size photo takes about 50 MB while it is being drawn.
  for (const { canvas, name, file } of tiles) {
    if (photos !== files) return;
    try {
      await drawThumb(canvas, file);
      if (photos !== files) return;
      canvas.hidden = false;
      name.hidden = true;
    } catch {}
  }
}

async function download() {
  if (!share || $('download').disabled) return;
  const { info, manifest } = share;
  let path = share.path;
  if (path === 'too-big' || path === 'no-space') return;
  $('download').disabled = true;
  $('card').setAttribute('aria-busy', 'true');
  const extentMulti = isV4Extent(share);
  const name = extentMulti ? safeName(manifest.name, true) : saveName(manifest);

  let writable = null;
  let handle = null;
  try {
    if (path === 'picker') {
      try {
        // Called before any other await so it still counts as the click's user gesture.
        handle = await window.showSaveFilePicker({ suggestedName: name });
      } catch (e) {
        if (e?.name === 'AbortError') return;
        if (e?.name !== 'SecurityError' || manifest.size > BLOB_MAX || info.ctSize > ctLen(BLOB_MAX)) {
          setStatus(t("Couldn't save the file there. Try another folder."), { error: true });
          return;
        }
        path = 'blob';
      }
      if (handle) {
        try {
          writable = await handle.createWritable();
        } catch {
          setStatus(t("Couldn't save the file there. Try another folder."), { error: true });
          return;
        }
      }
    }

    releaseSaved();
    ctrl = new AbortController();
    const signal = ctrl.signal;
    const rate = new TransferRate();
    let done = 0;
    const onProgress = (n) => {
      done = n;
      rate.add(n);
      $('progress').value = manifest.size ? n / manifest.size : 1;
      $('progress-text').textContent = translateProgress(progressText(n, manifest.size, rate));
    };
    // Refresh between chunks too, so a stall turns into "Waiting for the network…".
    const tick = setInterval(() => ($('progress-text').textContent = translateProgress(progressText(done, manifest.size, rate))), 1000);
    $('progress-row').hidden = false;
    onProgress(0);
    setStatus(t('Downloading and decrypting…'));
    keepAwake(true);
    addEventListener('beforeunload', warnOnLeave);
    try {
      let file;
      const downloadName = name;
      if (info.v === 4) {
        if (!extentMulti && writable) {
          // Single-file v4 with File System Access picker streams directly to disk (O(1) RAM).
          await streamV4PlainToWriter(share.id, share.keys, info, manifest, writable, {
            token: share.token,
            signal,
            onProgress,
          });
          setStatus(t('Saved {name}.', { name: downloadName }));
        } else {
          const plainBytes = await fetchV4AllBytes(share.id, share.keys, info, manifest, {
            token: share.token,
            signal,
            onProgress,
          });
          file = extentMulti
            ? buildStoreZipBlob(manifest.files, plainBytes)
            : new Blob([plainBytes], { type: mediaType(downloadName) || 'application/octet-stream' });
          if (writable) {
            await writable.write(file);
            await writable.close();
            setStatus(t('Saved {name}.', { name: downloadName }));
          } else {
            offerFile(file, downloadName);
          }
        }
        markReceived(share, Boolean(writable));
        $('download').hidden = Boolean(share.info.once && writable);
        $('download').textContent = t('Download again');
        $('invite').hidden = false;
        $('get-app').hidden = true;
      } else {
        if (writable) {
          await pipeDecrypted(share, onProgress, signal, writable);
          setStatus(t('Saved {name}.', { name }));
          file = await handle.getFile().catch(() => null);
        } else {
          file = path === 'opfs' ? await saveToOpfs(share, onProgress, signal) : await saveToBlob(share, onProgress, signal);
        }
        let type = manifest.zipped ? undefined : mediaType(name);
        // A single video that is saved as usual has nothing to preview.
        if (type?.startsWith('video/') && !savesPhotos(manifest)) type = undefined;
        const media = !file ? [] : manifest.zipped ? await zipMedia(file).catch(() => []) : type ? [new File([file], name, { type })] : [];
        const apart = !writable && savesPhotos(manifest) && media.length === fileCount(manifest);
        if (apart) {
          if (manifest.zipped) {
            activeUrl = URL.createObjectURL(file);
            $('photos-zip').href = activeUrl;
            $('photos-zip').download = name;
            $('photos-zip').hidden = false;
          }
          setStatus(t('Ready. Save them from the previews above.'));
        } else if (!writable) {
          offerFile(file, name);
        }
        markReceived(share, Boolean(writable));
        showPhotos(media);
        $('files').hidden = apart; // The previews show the same files.
        $('download').hidden = apart || Boolean(share.info.once && writable); // Saved to disk: a one-download link has closed.
        $('download').textContent = t('Download again');
        $('invite').hidden = false;
        $('get-app').hidden = true; // The invite has the same link.
      }
    } catch (e) {
      if (writable) await writable.abort().catch(() => {});
      if (signal.aborted) setStatus(t('Download cancelled.'));
      else setStatus(`${t('Download failed.')} ${downloadError(e)}`, { error: true });
    } finally {
      clearInterval(tick);
      removeEventListener('beforeunload', warnOnLeave);
      keepAwake(false);
    }
  } finally {
    ctrl = null;
    const returnFocus = $('progress-row').contains(document.activeElement);
    $('progress-row').hidden = true;
    $('card').removeAttribute('aria-busy');
    $('download').disabled = false;
    if (returnFocus) {
      if (!$('download').hidden) $('download').focus();
      else (!$('photos-save').hidden ? $('photos-save') : $('photo-list').querySelector('button') ?? (!$('photos-zip').hidden ? $('photos-zip') : null))?.focus();
    }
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
  status.textContent = t('Sending…');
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
      status.textContent = t('Thanks. Your report was sent.');
      send.hidden = true;
      $('report-cancel').textContent = t('Close');
    } else if (res.status === 429) {
      throw new Error(t('Too many requests. Try again in a minute.'));
    } else if (res.status === 404) {
      throw new Error(t('This file is no longer available.'));
    } else {
      throw new Error(t("Couldn't send the report. Try again."));
    }
  } catch (e) {
    status.className = 'error';
    status.textContent = e instanceof TypeError ? t("Couldn't reach Odin. Check your connection and try again.") : e.message;
  } finally {
    send.disabled = false;
  }
}

let prewarmTimer = null;
function prewarmWords(value) {
  if (prewarmTimer !== null) clearTimeout(prewarmTimer);
  prewarmTimer = setTimeout(() => {
    prewarmTimer = null;
    try {
      const parsed = parseShareCode(extractShareInput(value));
      if (parsed.id === null) wordsRoot(parsed.secret).catch(() => {});
    } catch {}
  }, 150);
}

/** Loads the browser's language and puts it in place of the English text in receive.html. */
async function translatePage() {
  const wanted = navigator.languages?.length ? navigator.languages : navigator.language ? [navigator.language] : [];
  const code = pickLanguage(wanted);
  if (code === 'en') return;
  try {
    setLanguage(code, (await import('./receive-text.js')).TEXT[code]);
  } catch {
    return; // English is better than nothing.
  }
  document.documentElement.lang = code;
  const nodes = document.createTreeWalker(document.documentElement, NodeFilter.SHOW_TEXT);
  while (nodes.nextNode()) {
    const english = nodes.currentNode.data.trim();
    if (english) nodes.currentNode.data = nodes.currentNode.data.replace(english, () => t(english));
  }
  for (const el of document.querySelectorAll('[aria-label]')) el.setAttribute('aria-label', t(el.getAttribute('aria-label')));
}

async function main() {
  cleanupOpfs();
  probeOpfs();
  await translatePage();
  // A link whose # became %23 (some apps encode it) still carries the secret, in the path.
  const linked = location.hash.length > 1 || /%23/i.test(location.pathname);
  const raw = linked ? extractShareInput(location.href) : null;
  let code = null;
  let problem = null;
  let notice = null;
  if (raw) {
    try {
      code = parseShareCode(raw);
    } catch (e) {
      problem = explain(e);
    }
  } else if (/^\/d\/([0-9A-Za-z]{8})?$/i.test(location.pathname)) {
    problem = t(MISSING_SECRET);
  } else if (!/^\/(d\/?)?$/i.test(location.pathname)) {
    notice = t("We couldn't find that page. If someone sent you files, paste the link in the box above.");
  }

  $('code').addEventListener('input', () => {
    $('code').removeAttribute('aria-invalid');
    prewarmWords($('code').value);
  });
  $('code-form').addEventListener('submit', (ev) => {
    ev.preventDefault();
    let typed;
    try {
      typed = parseShareCode(extractShareInput($('code').value));
    } catch (e) {
      $('code').setAttribute('aria-invalid', 'true');
      setStatus(explain(e), { error: true });
      return;
    }
    $('code').removeAttribute('aria-invalid');
    open(typed, $('code').value);
  });
  // A new link in the same tab only changes the hash, so start over from it.
  addEventListener('hashchange', () => location.reload());
  // A persisted page can come back with the back button, and its previews with it.
  addEventListener('pagehide', (ev) => ev.persisted || releaseSaved());
  document.addEventListener('visibilitychange', () => {
    // The browser drops the wake lock when the tab is hidden; take it again on return.
    if (ctrl && document.visibilityState === 'visible') {
      wakeLock = null;
      keepAwake(true);
    }
  });
  $('download').addEventListener('click', () => download());
  $('cancel').addEventListener('click', () => ctrl?.abort());
  $('copy-link').addEventListener('click', () => copyLink(true));
  // Copy first, so the app can offer "Open the link you copied?" once it is installed.
  $('get-app').addEventListener('click', () => copyLink(false));
  $('open-app').addEventListener('click', () => copyLink(false));
  $('photos-save').addEventListener('click', () => savePhotos(photos, true));
  $('report-open').addEventListener('click', () => {
    $('report-status').textContent = '';
    $('report-send').hidden = false;
    $('report-cancel').textContent = t('Cancel');
    setReportOpen(true);
  });
  $('report-cancel').addEventListener('click', () => setReportOpen(false));
  $('report-form').addEventListener('submit', sendReport);

  if (code) return open(code, raw);
  $('code-form').hidden = false;
  if (raw) $('code').value = raw;
  if (problem) setStatus(problem, { error: true });
  else if (notice) setStatus(notice);
}

if (typeof document !== 'undefined') main();
