import type { Env, FileRecord } from '../types';
import { crockford } from './code';
import { shareDO } from './share_do';

/**
 * Generates a fresh 8-symbol Crockford id unused in both ShareDO (when bound)
 * and KV_METADATA (legacy records during migration).
 */
export async function allocateId(env: Env, candidate = () => crockford(8)): Promise<string> {
  for (let i = 0; i < 5; i++) {
    const id = candidate();
    const doStub = shareDO(env, id);
    const [inDo, inKv] = await Promise.all([
      doStub ? doStub.getRecord() : Promise.resolve(null),
      env.KV_METADATA.get(id),
    ]);
    if (inDo === null && inKv === null) return id;
  }
  throw new Error('id collision after 5 tries');
}

/**
 * Reads a share record from ShareDO first (strongly consistent), falling back
 * to KV_METADATA for pre-migration records or deploys without `SHARE_DO`.
 */
export async function getShareRecord(env: Env, id: string): Promise<{ record: FileRecord; source: 'do' | 'kv' } | null> {
  const doStub = shareDO(env, id);
  if (doStub) {
    const rec = await doStub.getRecord();
    if (rec) return { record: rec, source: 'do' };
  }
  const kvRec = await env.KV_METADATA.get<FileRecord>(id, 'json');
  if (kvRec) return { record: kvRec, source: 'kv' };
  return null;
}

/**
 * A share record that readers can open now: complete and not expired, or a v4 share that is open while it
 * still uploads (ShareDO only hands out an uploading record that has not timed out).
 */
export async function getOpenShareRecord(
  env: Env,
  id: string,
): Promise<{ record: FileRecord; source: 'do' | 'kv' } | null> {
  const found = await getShareRecord(env, id);
  if (!found) return null;
  const { record, source } = found;
  if (source === 'do' && record.v === 4 && record.status === 'uploading' && record.manifest) return found;
  if (record.status !== 'complete' || !(Date.parse(record.expiresAt ?? '') > Date.now())) return null;
  return found;
}
