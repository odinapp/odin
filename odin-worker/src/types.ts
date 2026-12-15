import type { TierName } from './lib/tier';

export interface Env {
  R2_BUCKET: R2Bucket;
  KV_METADATA: KVNamespace;
  UPLOAD_TOKEN_KEY: string;
  RL_INIT: RateLimit;
  RL_READ: RateLimit;
  ASSETS: Fetcher;
  /** Comma-separated SHA-256 signing-cert fingerprints for Android App Links. */
  ANDROID_CERT_SHA256?: string;
}

export interface FileRecord {
  status: 'uploading' | 'complete';
  r2Key: string;
  uploadId: string;
  ctSize: number;
  partCount: number;
  salt: string;
  manifest: string;
  ownerHash: string;
  tier: TierName;
  expiryDays: number;
  createdAt: string;
  expiresAt?: string;
}
