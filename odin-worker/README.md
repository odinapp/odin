# odin-worker

Cloudflare Workers backend for Odin. It stores and serves ciphertext only. Clients encrypt before upload and decrypt after download; the worker never sees a key, a filename or plaintext. See `docs/superpowers/specs/2026-12-15-v3-e2e-transport.md` for the format.

| Layer | Purpose |
|-------|---------|
| R2 (`R2_BUCKET`) | Ciphertext, uploaded in 8 MiB parts with the multipart API |
| KV (`KV_METADATA`) | One record per file: status, salt, sealed manifest, size, owner secret hash |
| Rate limits (`RL_INIT`, `RL_READ`) | Per IP (IPv6 per /64): 5 inits and 60 reads per minute |

## API

| Method | Path | Auth | Body / response |
|--------|------|------|-----------------|
| `POST` | `/api/v3/uploads` | `RL_INIT` + tier | `{ctSize, expiryDays, salt, manifest}` → `{id, ownerSecret, uploadToken, partSize, partCount}` |
| `PUT` | `/api/v3/uploads/:id/parts/:n` | `Bearer <uploadToken>` | Raw part bytes with an exact `Content-Length` → `{n, etag}` |
| `POST` | `/api/v3/uploads/:id/complete` | `Bearer <uploadToken>` | `{parts: [{n, etag}]}` → `{id, expiresAt}` |
| `DELETE` | `/api/v3/uploads/:id` | `RL_READ` + `Bearer <ownerSecret>` | Aborts an upload or deletes a file → 204 |
| `GET` | `/api/v3/files/:id` | `RL_READ` | `{v: 3, salt, manifest, ctSize, expiresAt}` |
| `GET` | `/api/v3/files/:id/payload` | `RL_READ` | Ciphertext. One `Range` → 206 with `Content-Range`. `Cache-Control: no-store` |
| `GET` | `/api/v3/config` | none | UI copy, `tiers`, `chunkSize`, `partSize` |
| `GET` | `/d/:id` | none | 404 for now |

- `id` is 8 Crockford base32 symbols. `salt` is 16 bytes and `manifest` is the sealed manifest (at most 64 KiB), both base64url without padding. `expiresAt` is an ISO 8601 string.
- Every part except the last is exactly `partSize` (8,388,736) bytes; the last is `ctSize - (partCount - 1) * partSize`. A missing `Content-Length` returns 411, a wrong one 400.
- Size is checked at init (413 above the tier), at every part, and at complete (422 if the stored size differs from `ctSize`; the upload is deleted).
- Init and complete need a `Content-Length` (411 without one) and a JSON body of at most 128 KiB (413 above it).
- Complete is idempotent, including a retry that races the first call. Info and payload return 404 while uploading, after expiry and after delete.
- A delete that races an in-flight complete can leave the record behind with no bytes: info returns 200 and payload 404 until it expires. Delete again to remove it.
- The payload is served with `X-Content-Type-Options: nosniff`, because the uploader chooses its bytes.
- Errors are `{"error": "..."}`. 429 responses carry `Retry-After`.

Tiers are in `src/lib/tier.ts`. Every upload is `free` (100 MiB, 1 day) until paid tiers exist.

## Expiry

- KV decides access: an uploading record has a 24h TTL, a complete one expires at `now + expiryDays`.
- R2 lifecycle rules delete the bytes. Objects live under `d1/`, `d7/` or `d30/` and expire after 2, 8 or 31 days. Incomplete multipart uploads are aborted after 1 day. A catch-all rule deletes any other object after 31 days, which covers objects left by the v1 worker. There is no cron.

## Setup

```bash
cd odin-worker
npm install
cp wrangler.toml.example wrangler.toml   # fill in bucket and KV ids; gitignored

# The only secret: signs upload tokens
openssl rand -base64 32 | npx wrangler secret put UPLOAD_TOKEN_KEY
echo "UPLOAD_TOKEN_KEY=<random>" > .dev.vars   # for local wrangler dev; gitignored

# Once per bucket. Without it, bytes are never deleted.
npx wrangler r2 bucket lifecycle set <bucket> --file r2-lifecycle.json
npx wrangler r2 bucket lifecycle list <bucket>

npm test          # vitest + miniflare, no wrangler.toml needed
npx wrangler dev
npx wrangler deploy
```

- `lifecycle set` replaces every rule on the bucket, including R2's default multipart abort rule, and deletes anything older than 31 days. Use a bucket that holds only Odin files.
- Coming from the v1 worker: remove `[triggers]` from your `wrangler.toml` (there is no scheduled handler now) and run `npx wrangler secret delete ENCRYPTION_METADATA_KEY`.
- `wrangler.toml.example` serves the worker on the custom domain `odin.prismwalls.com`. The zone must be on the same Cloudflare account.
- Rate-limit bindings need Workers Paid.
- Tests use a fixed `UPLOAD_TOKEN_KEY` from `vitest.config.ts`. Never reuse it in production.
