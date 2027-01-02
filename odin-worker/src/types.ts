import type { FreeQuota } from './lib/quota';
import type { ShareDO } from './lib/share_do';
import type { ShareState } from './lib/share_state';
import type { TierName } from './lib/tier';

export interface Env {
  R2_BUCKET: R2Bucket;
  KV_METADATA: KVNamespace;
  UPLOAD_TOKEN_KEY: string;
  RL_INIT: RateLimit;
  RL_READ: RateLimit;
  /** Optional so a deploy without the binding keeps working; see wrangler.toml.example. */
  RL_PART?: RateLimit;
  ASSETS: Fetcher;
  /** Daily free allowance per network. Optional so a deploy without the binding keeps working (no allowance). */
  FREE_QUOTA?: DurableObjectNamespace<FreeQuota>;
  /** Unified strongly-consistent share state + metadata + R2 expiry alarm per share id. Replaces KV for new uploads. */
  SHARE_DO?: DurableObjectNamespace<ShareDO>;
  /** Legacy opened/downloaded + one-download state for pre-ShareDO KV records. Optional. */
  SHARE_STATE?: DurableObjectNamespace<ShareState>;
  /** Anonymous totals. Optional: without it nothing is counted. */
  METRICS?: AnalyticsEngineDataset;
  /** Largest free share in bytes. Unset: 1 GiB. Lower it to throttle free uploads without an app release. */
  FREE_MAX_BYTES?: string;
  /** Free bytes one network may start per UTC day. Unset: 10 GiB. */
  FREE_DAILY_BYTES?: string;
  /** Comma-separated SHA-256 signing-cert fingerprints for Android App Links. */
  ANDROID_CERT_SHA256?: string;
  /** Semver like "2.0.1". Apps reporting a lower X-App-Version get 426 on upload init. Unset: no minimum. */
  MIN_APP_VERSION?: string;
  /** Discord or Slack incoming-webhook URL, pinged with id, reason and country on each abuse report. */
  REPORT_WEBHOOK_URL?: string;
  /** Optional secret enabling authenticated admin takedown (`GET`/`DELETE /api/v3/admin/takedown/:id`). */
  ADMIN_TAKEDOWN_KEY?: string;
  /** Optional R2 S3 API credentials enabling zero-proxy presigned PUT/GET URLs for v4 shares. */
  R2_ACCOUNT_ID?: string;
  R2_BUCKET_NAME?: string;
  R2_ACCESS_KEY_ID?: string;
  R2_SECRET_ACCESS_KEY?: string;
  /** RevenueCat V2 secret key (customer information read). Unset: every upload is free. */
  REVENUECAT_SECRET_KEY?: string;
  REVENUECAT_PROJECT_ID?: string;
  /** RevenueCat entitlement ids that map to the `month` and `week` tiers. */
  REVENUECAT_ENTITLEMENT_MONTH?: string;
  REVENUECAT_ENTITLEMENT_WEEK?: string;
}

export interface FileRecord {
  /** Protocol version (absent or 3 = legacy single-object ZIP; 4 = independent 32 MiB parts + raw extent). */
  v?: 3 | 4;
  /** Payload layout for v4 shares (`extent` = raw concatenated files with manifest offsets, no ZIP). */
  layout?: 'zip' | 'extent';
  /** Per-part ciphertext size in bytes for v4 shares (default 32 MiB). */
  partSize?: number;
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
  /** The link closes after one download. */
  once?: true;
  /** Keys are derived via per-share rate-limited P-256 OPRF instead of Argon2id. */
  oprf?: true;
  createdAt: string;
  expiresAt?: string;
}
