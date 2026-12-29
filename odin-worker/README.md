# odin-worker

Cloudflare Workers backend for Odin. It stores and serves ciphertext only. Clients encrypt before upload and decrypt after download; the worker never sees a key, a filename or plaintext. See `docs/superpowers/specs/2026-12-15-v3-e2e-transport.md` for the format.

| Layer | Purpose |
|-------|---------|
| R2 (`R2_BUCKET`) | Ciphertext, uploaded in 8 MiB parts with the multipart API |
| KV (`KV_METADATA`) | One record per file: status, salt, sealed manifest, size, owner secret hash |
| Rate limits (`RL_INIT`, `RL_READ`, `RL_PART`) | Per IP (IPv6 per /64): 5 inits, 300 reads, 1200 part PUTs/completes and, counted apart, 1200 download requests per minute (see `wrangler.toml.example`). `RL_PART` is optional: without it uploads skip it and downloads count against `RL_READ` |
| Durable Object (`SHARE_STATE`) | Per upload: opened and downloaded (yes or no), and the claim on a one-download link. Optional: without it both features are off |

## API

| Method | Path | Auth | Body / response |
|--------|------|------|-----------------|
| `POST` | `/api/v3/uploads` | `RL_INIT` + tier | `{ctSize, expiryDays, salt, manifest, once?}` → `{id, ownerSecret, uploadToken, partSize, partCount}`. 426 `{error: "update_required", minAppVersion}` when `X-App-Version` is below `MIN_APP_VERSION`. Optional `X-Odin-Customer` for paid tiers; 503 `{error: "billing_unavailable"}` when the plan can't be checked |
| `POST` | `/api/v3/reports` | `RL_INIT` | `{id, reason, details?, contact?, link?}` (at most 8 KB) → 202 `{ok: true}`. 400 bad input, 404 unknown or expired file |
| `PUT` | `/api/v3/uploads/:id/parts/:n` | `Bearer <uploadToken>`, then optional `RL_PART` | Raw part bytes with an exact `Content-Length` → `{n, etag}` |
| `POST` | `/api/v3/uploads/:id/complete` | `Bearer <uploadToken>`, then optional `RL_PART` | `{parts: [{n, etag}]}` → `{id, expiresAt}` |
| `DELETE` | `/api/v3/uploads/:id` | `RL_READ` + `Bearer <ownerSecret>` | Aborts an upload or deletes a file → 204 |
| `GET` | `/api/v3/uploads/:id` | `RL_PART` + `Bearer <ownerSecret>` | `{opened, downloaded}` for the sender; `{}` without `SHARE_STATE` |
| `GET` | `/api/v3/files/:id` | `RL_READ` | `{v: 3, salt, manifest, ctSize, expiresAt, once?}` |
| `GET` | `/api/v3/files/:id/payload` | `RL_PART` | Ciphertext. One `Range` → 206 with `Content-Range`. `Cache-Control: no-store`. One-download links: 404 `used`, 429 `in_use` (send `X-Odin-Download`) |
| `POST` | `/api/v3/files/:id/received` | `RL_PART` | The client saved every byte → 204 |
| `GET` | `/api/v3/config` | none | `{tiers, chunkSize, partSize, singleUploadMaxBytes, minAppVersion, oneDownload}` (`minAppVersion` is `null` when unset) |
| `GET` | `/d/:id` | none | The receive page (`public/receive.html`). 404 unless `:id` is 8 letters or digits |
| `GET`, `HEAD` | `/privacy` | none | The privacy policy (`public/privacy.html`), with the same headers as the receive page |
| `GET` | the files in `STATIC_FILES` (`src/handlers/web.ts`) | none | Scripts, styles, fonts and images. Nothing else in `public/` is served. `scene.js` is built from `scene/` with `npm run build:scene` |
| `GET` | `/.well-known/assetlinks.json` | none | Android App Links for `com.odin.odin`, from `ANDROID_CERT_SHA256`. 404 when no valid fingerprints are configured |

- `id` is 8 Crockford base32 symbols. `salt` is 16 bytes and `manifest` is the sealed manifest (at most 64 KiB), both base64url without padding. `expiresAt` is an ISO 8601 string.
- Every part except the last is exactly `partSize` (8,388,736) bytes; the last is `ctSize - (partCount - 1) * partSize`. A missing `Content-Length` returns 411, a wrong one 400.
- Size is checked at init (413 above the tier), at every part, and at complete (422 if the stored size differs from `ctSize`; the upload is deleted).
- Init and complete need a `Content-Length` (411 without one) and a JSON body of at most 128 KiB (413 above it).
- Complete is idempotent, including a retry that races the first call. Info and payload return 404 while uploading, after expiry and after delete.
- A delete that races an in-flight complete can leave the record behind with no bytes: info returns 200 and payload 404 until it expires. Delete again to remove it.
- Every response sets baseline security headers: `X-Content-Type-Options: nosniff`, `Referrer-Policy: no-referrer` and `Content-Security-Policy: default-src 'none'; frame-ancestors 'none'` (HTML pages override the CSP with the page policy below).
- Errors are `{"error": "..."}` with `Cache-Control: no-store`. 429 and 503 responses carry `Retry-After`.

## Receive page

`https://odin.prismwalls.com/d/<ID>#<SECRET>` opens `public/receive.html`. The browser never sends the fragment. The page keeps it in the address bar, so a copied address, a bookmark or "open in browser" from another app still opens the files; anyone who sees the address can open them until the link ends. `public/receive.js` fetches the file record, derives the keys with `public/odin-v3.js` (WebCrypto), shows the manifest, and decrypts the payload on Download:

- With `showSaveFilePicker` (Chromium desktop, Chrome Android 132+), it streams to disk at any size.
- Otherwise `public/save-worker.js` decrypts to the browser's private storage (OPFS), as far as there is room.
- Without OPFS (private tabs, old browsers) it decrypts into memory and saves a Blob, up to 250 MiB (`BLOB_MAX`), 100 MiB on an iPhone. Larger files point to a normal tab, the app or a computer.

A dropped connection asks only for the bytes that are still missing (`fetchPayload` in `public/odin-v3.js`). Photos and videos in a share get previews and their own Save button; on an iPhone that is the share sheet, the only way from a web page into Photos.

The page speaks the browser's language when `public/receive-text.js` has it (Spanish, Hindi, French, Portuguese, Indonesian), else English. The table is keyed by the English text, so a new or changed text needs a line in every language; a test checks that.

This page and every other HTML page (`/`, `/terms`, `/privacy` and the 404 page) are sent with `Content-Security-Policy: default-src 'none'; script-src 'self' 'wasm-unsafe-eval'; style-src 'self'; connect-src 'self'; img-src data:; base-uri 'none'; form-action 'none'; frame-ancestors 'none'` (`/` also allows `img-src 'self'`), `Referrer-Policy: no-referrer`, `X-Content-Type-Options: nosniff`, `X-Frame-Options: DENY`, `Cross-Origin-Opener-Policy: same-origin` and `Cache-Control: no-store, no-transform` (`no-transform` stops Cloudflare from adding its analytics script to the page). Every other response (static assets, JSON including errors, and payloads) receives `Content-Security-Policy: default-src 'none'; frame-ancestors 'none'`, `Referrer-Policy: no-referrer` and `X-Content-Type-Options: nosniff`; the two worker scripts have their own CSP (`src/handlers/web.ts`). The page loads nothing from other origins. Files come from the `ASSETS` binding (`[assets]` in `wrangler.toml.example`), with `run_worker_first` so the worker picks what is public and sets the headers.

`ANDROID_CERT_SHA256` is a comma-separated list of 32-byte SHA-256 cert fingerprints (`AA:BB:...`, 64-char hex, or with an optional `SHA256:` prefix): the upload key and the Play App Signing key. Entries are normalized to uppercase colon-separated pairs, deduplicated, and invalid entries are dropped; `/.well-known/assetlinks.json` returns 404 when no valid fingerprints remain. Set it under `[vars]` in `wrangler.toml`, or in `.dev.vars` for `wrangler dev`.

Tiers are in `src/lib/tier.ts`: `free` (1 GiB, 1 day), `week` (5 GiB, 1 or 7 days) and `month` (5 GiB, 1, 7 or 30 days). `FREE_MAX_BYTES` and `FREE_DAILY_BYTES` in `wrangler.toml` move the free limit and the daily allowance per network.

## Paid tiers (RevenueCat)

- The app sends the subscriber's RevenueCat app user id in `X-Odin-Customer` on `POST /api/v3/uploads`. It must be 1 to 100 printable ASCII characters with no whitespace or `/`; anything else is free.
- `resolveTier` calls `GET https://api.revenuecat.com/v2/projects/{REVENUECAT_PROJECT_ID}/customers/{id}/active_entitlements` with a 3-second timeout. `REVENUECAT_ENTITLEMENT_MONTH` and `REVENUECAT_ENTITLEMENT_WEEK` map entitlement ids to `month` and `week`; monthly wins, and entitlements whose `expires_at` has passed are ignored. A 404 (unknown customer) is free.
- Paid results are cached in KV as `rc:<sha256 hex of the id>` for `min(300 s, time until the entitlement expires)`, and not at all below KV's 60 s minimum. Free is never cached, so a new purchase works at once. The raw id is never logged or stored, and the file record keeps only `tier`.
- When RevenueCat times out, fails or returns 429 or 5xx, an upload that fits the free tier goes ahead as free. One that needs a paid tier gets 503 `{error: "billing_unavailable"}` with `Retry-After: 30`.
- `REVENUECAT_SECRET_KEY` is a V2 secret key with read-only customer information access: `npx wrangler secret put REVENUECAT_SECRET_KEY`. Without it every upload is free.

## Reports and forced update

- **Reports.** `reason` is `illegal`, `csam`, `malware`, `copyright`, `harassment` or `other`. `details` is at most 1000 characters, `contact` 200, `link` 300. `link` is the full share link or code with its key, sent only when the reporter opts in so the owner can open the file. Each report is stored in KV as `report:<id>:<ms>-<random>` with a 90-day expiry: `{id, reason, details, contact, link, at, country}`. The IP is never stored. List them with `tool/admin/reports.sh` and remove a file with `tool/admin/takedown.sh` (dry run by default; see `docs/release.md`).
- **`REPORT_WEBHOOK_URL`** (optional): a Discord or Slack incoming-webhook URL. Each report posts `{"content": ..., "text": ...}` with the file id, reason and country only (never `link`, `contact` or `details`). Failures are ignored. Treat the URL as a secret: `npx wrangler secret put REPORT_WEBHOOK_URL`.
- **`MIN_APP_VERSION`** (optional, semver such as `2.0.1`, set under `[vars]`): apps whose `X-App-Version` (`2.0.1` or `2.0.1+9`) is lower get 426 on `POST /api/v3/uploads` and show an "Update Odin" page. A missing or unparseable header, such as the CLI's `odin-cli/...`, is never blocked. Unset means no minimum. The comparison is `src/lib/version.ts`.

## Expiry

- KV decides access: an uploading record has a 24h TTL, a complete one expires at `now + expiryDays`.
- R2 lifecycle rules delete the bytes. Objects live under `d1/`, `d7/` or `d30/` and expire after 2, 8 or 31 days. Incomplete multipart uploads are aborted after 1 day. A catch-all rule deletes any other object after 31 days, which covers objects left by the v1 worker. There is no cron.

## Setup

```bash
cd odin-worker
npm install
cp wrangler.toml.example wrangler.toml   # fill in bucket and KV ids and ANDROID_CERT_SHA256; gitignored

# Required secret: signs upload tokens
openssl rand -base64 32 | npx wrangler secret put UPLOAD_TOKEN_KEY
# Optional: paid tiers (RevenueCat V2 secret key, read-only customer information)
npx wrangler secret put REVENUECAT_SECRET_KEY
echo "UPLOAD_TOKEN_KEY=<random>" > .dev.vars   # for local wrangler dev; gitignored

# Once per bucket. Without it, bytes are never deleted.
npx wrangler r2 bucket lifecycle set <bucket> --file r2-lifecycle.json
npx wrangler r2 bucket lifecycle list <bucket>

npm test          # vitest + miniflare, no wrangler.toml needed
npx wrangler dev
npx wrangler deploy
```

- `lifecycle set` replaces every rule on the bucket, including R2's default multipart abort rule, and deletes anything older than 31 days. Use a bucket that holds only Odin files.
- `wrangler.toml.example` serves the worker on the custom domain `odin.prismwalls.com`. The zone must be on the same Cloudflare account.
- Rate-limit bindings need Workers Paid.
- Tests use a fixed `UPLOAD_TOKEN_KEY` from `vitest.config.mts`. Never reuse it in production.
