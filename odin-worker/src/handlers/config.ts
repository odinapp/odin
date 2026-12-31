import type { Env } from '../types';
import { CHUNK_PT, PART_SIZE } from '../lib/v3';
import { tiersFor } from '../lib/tier';
import { parseVersion } from '../lib/version';

export function minAppVersion(env: Env): string | null {
  const v = env.MIN_APP_VERSION?.trim();
  return v && parseVersion(v) ? v : null;
}

export function handleConfig(env: Env): Response {
  return Response.json({
    tiers: tiersFor(env),
    chunkSize: CHUNK_PT,
    partSize: PART_SIZE,
    singleUploadMaxBytes: PART_SIZE,
    minAppVersion: minAppVersion(env),
    oneDownload: env.SHARE_DO !== undefined || env.SHARE_STATE !== undefined,
  });
}
