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
// Messages in:  {probe: true} | {id, key, ctSize, plainSize, file, token?}
// Messages out: {ready: bool} | {done: bytes} | {saved: true} | {error, name, status?, code?}
import { decryptStream, fetchPayload, PARALLEL_MIN_BYTES, PARALLEL_STREAMS, planRanges, rangeMatches } from './odin-v3.js';

const PROGRESS_MS = 60;

function nowMs() {
  return typeof performance !== 'undefined' ? performance.now() : Date.now();
}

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

    let totalDone = 0;
    let lastReportAt = -Infinity;
    let lastReportDone = -1;
    const reportProgress = (force = false) => {
      const now = nowMs();
      if (force || now - lastReportAt >= PROGRESS_MS || totalDone >= data.plainSize) {
        if (totalDone !== lastReportDone) {
          lastReportAt = now;
          lastReportDone = totalDone;
          postMessage({ done: totalDone });
        }
      }
    };

    const runSingle = async (initialRes) => {
      const res = initialRes ?? (await fetchPayload(data.id, data.ctSize, { token: data.token }));
      let at = 0;
      await res.body.pipeThrough(decryptStream({ payload: data.key }, { ctSize: data.ctSize, plainSize: data.plainSize })).pipeTo(
        new WritableStream({
          async write(chunk) {
            const n = await access.write(chunk, { at });
            // A full disk can write part of a chunk without throwing. Going on would save a damaged file.
            if (n !== chunk.byteLength) throw Object.assign(new Error('short write'), { name: 'QuotaExceededError' });
            at += n;
            totalDone = at;
            reportProgress();
          },
        }),
      );
      reportProgress(true);
    };

    const runParallel = async () => {
      const ranges = planRanges(data.ctSize, data.plainSize, PARALLEL_STREAMS);
      const ac = new AbortController();
      let failure = null; // The first one. It cancels the other ranges, which then fail too.
      const settled = await Promise.allSettled(
        ranges.map((range) =>
          fetchPayload(data.id, data.ctSize, { range, signal: ac.signal, token: data.token }).catch((e) => {
            failure ??= e;
            ac.abort();
            throw e;
          }),
        ),
      );
      if (failure) {
        await Promise.all(settled.map((s) => (s.status === 'fulfilled' ? s.value.body?.cancel().catch(() => {}) : null)));
        throw failure;
      }
      const responses = settled.map((s) => s.value);
      if (!responses.every((res, idx) => rangeMatches(res, ranges[idx], data.ctSize))) {
        if (responses[0].status === 200 && responses[0].body) {
          await Promise.all(responses.slice(1).map((res) => res.body?.cancel().catch(() => {})));
          return runSingle(responses[0]);
        }
        ac.abort();
        await Promise.all(responses.map((res) => res.body?.cancel().catch(() => {})));
        return runSingle(null);
      }

      // Serialize handle writes (Safari < 16.4 has async access handles) while fetches and WebCrypto run concurrently.
      let writeChain = Promise.resolve();
      const writeAt = (chunk, at) => {
        const job = writeChain.then(async () => {
          if (ac.signal.aborted) return;
          const n = await access.write(chunk, { at });
          if (n !== chunk.byteLength) throw Object.assign(new Error('short write'), { name: 'QuotaExceededError' });
          totalDone += n;
          reportProgress();
        });
        writeChain = job.catch(() => {});
        return job;
      };

      try {
        await Promise.all(
          ranges.map((r, idx) => {
            let offset = r.plainOffset;
            return responses[idx].body
              .pipeThrough(
                decryptStream(
                  { payload: data.key },
                  { ctSize: data.ctSize, plainSize: data.plainSize, startChunk: r.startChunk, endChunk: r.endChunk },
                ),
              )
              .pipeTo(
                new WritableStream({
                  write(chunk) {
                    const at = offset;
                    offset += chunk.byteLength;
                    return writeAt(chunk, at);
                  },
                }),
                { signal: ac.signal },
              );
          }),
        );
        await writeChain;
        reportProgress(true);
      } catch (e) {
        ac.abort();
        await Promise.all(responses.map((res) => res.body?.cancel().catch(() => {})));
        throw e;
      }
    };

    if (data.ctSize >= PARALLEL_MIN_BYTES) await runParallel();
    else await runSingle(null);
    await access.flush();
    // Close before reporting: the page reads the file next, and terminates this worker.
    await access.close();
    access = null;
    postMessage({ saved: true });
  } catch (e) {
    postMessage({ error: String(e?.message ?? e), name: e?.name ?? 'Error', status: e?.status, code: e?.code });
  } finally {
    await access?.close();
  }
};
