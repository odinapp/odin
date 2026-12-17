// Saves a big download on browsers without showSaveFilePicker (iPhone and iPad, Android, Firefox,
// desktop Safari): fetch, decrypt and write to the Origin Private File System (OPFS) here, so the
// file goes to disk and never sits in memory. The page then saves the finished file with <a download>.
//
// Support (MDN browser-compat-data, December 2026): createSyncAccessHandle exists only in dedicated
// workers. Chrome 102 (Android 109), Safari and iOS 15.2, Firefox 111. This is a module worker,
// which needs Chrome 80, Safari 15 and Firefox 114. Safari before 16.4 returned promises from the
// handle's methods, so every call is awaited. Private windows may refuse OPFS; the probe below reports
// that and the page falls back.
//
// Messages in:  {probe: true} | {id, key, ctSize, plainSize, file}
// Messages out: {ready: bool} | {done: bytes} | {saved: true} | {error, name, status?}
import { decryptStream } from './odin-v3.js';

onmessage = async ({ data }) => {
  if (data.probe) {
    let ready = false;
    try {
      await navigator.storage.getDirectory();
      ready = typeof FileSystemFileHandle.prototype.createSyncAccessHandle === 'function';
    } catch {}
    postMessage({ ready });
    return;
  }
  let access = null;
  try {
    const dir = await navigator.storage.getDirectory();
    const handle = await dir.getFileHandle(data.file, { create: true });
    access = await handle.createSyncAccessHandle();
    await access.truncate(0);
    let res;
    try {
      res = await fetch(`/api/v3/files/${data.id}/payload`, { cache: 'no-store' });
    } catch {
      throw Object.assign(new Error('network'), { name: 'NetworkError' });
    }
    if (!res.ok || !res.body) {
      await res.body?.cancel().catch(() => {});
      postMessage({ error: 'http', status: res.status });
      return;
    }
    let at = 0;
    await res.body.pipeThrough(decryptStream({ payload: data.key }, { ctSize: data.ctSize, plainSize: data.plainSize })).pipeTo(
      new WritableStream({
        async write(chunk) {
          const n = await access.write(chunk, { at });
          // A full disk can write part of a chunk without throwing. Going on would save a damaged file.
          if (n !== chunk.byteLength) throw Object.assign(new Error('short write'), { name: 'QuotaExceededError' });
          at += n;
          postMessage({ done: at });
        },
      }),
    );
    await access.flush();
    // Close before reporting: the page reads the file next, and terminates this worker.
    await access.close();
    access = null;
    postMessage({ saved: true });
  } catch (e) {
    postMessage({ error: String(e?.message ?? e), name: e?.name ?? 'Error' });
  } finally {
    await access?.close();
  }
};
