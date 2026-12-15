# odin-worker

Cloudflare Workers backend for the Odin file-sharing app.

## Architecture

| Layer | Technology | Purpose |
|-------|-----------|---------|
| Compute | Cloudflare Workers (TypeScript) | HTTP handlers + hourly cron |
| File storage | Cloudflare R2 | Binary file blobs, keyed by `<token>/<filename>` |
| Metadata | Cloudflare KV | Upload metadata (24h TTL) + cleanup entries (48h TTL) |
| Expiry | Cron Trigger (`0 * * * *`) | Hourly physical deletion of expired R2 objects |

## API

All routes are relative to the worker URL (set `PUBLIC_URL` in `wrangler.toml` after deploying).

| Method | Path | Description |
|--------|------|-------------|
| `GET` | `/api/v1/config/` | Static app config consumed by the Flutter client |
| `POST` | `/api/v1/file/upload/` | Upload one or more files (multipart/form-data) |
| `GET` | `/api/v1/file/info/` | Fetch file metadata by token (`?token=<code>`) |
| `GET` | `/api/v1/file/download/` | Download file bytes by token (`?token=<code>`) |
| `GET` | `/d/:token` | Not implemented. Always returns 404 |
| `GET/DELETE` | `/delete/:token?secret=<s>` | Delete file with secret validation |

### Upload request

`POST /api/v1/file/upload/` accepts `multipart/form-data` with:

| Field | Type | Description |
|-------|------|-------------|
| `file` / `media` | File | One or more file parts (2+ `file`/`media` entries are zipped into `files.zip`) |
| `totalFileSize` | string | Declared total size in bytes (used for early rejection) |
| `encryptionKey` | string | Optional. Base64url container key; the worker wraps it and stores it in KV |
| `manifestPreview` | string | Optional. JSON object stored with the metadata |
| `fileCount`, `originalTotalFileSize`, `isArchive` | string | Optional. Stored with the metadata |

Max total size: **100 MB**.

### Upload response

```json
{
  "token": "aB3kR9mQ",
  "deleteToken": "https://<your-worker>.workers.dev/delete/aB3kR9mQ?secret=XYZ..."
}
```

`token` is the 8-character file code. The recipient enters it in the download field. `deleteToken` is a full delete URL.

## Encryption

This is encryption at rest. It is not end-to-end. The server can read every file that is uploaded with a key.

- The client encrypts the file into an `ODINENC2` container (AES-256-GCM, random 32-byte key). See `packages/odin_core/lib/src/crypto_container.dart`.
- The client sends the key in the `encryptionKey` field. The worker wraps it with `ENCRYPTION_METADATA_KEY` (AES-GCM, `ODK1.` prefix) and stores the wrapped key in KV.
- On download, the worker unwraps the key, decrypts the container and returns plaintext with `X-Odin-Encrypted: true`.
- If a file is uploaded without `encryptionKey`, it is stored and served as is with `X-Odin-Encrypted: false`.
- Share links with a `#k=<key>` fragment are not implemented. The token carries no key.
- If `ENCRYPTION_METADATA_KEY` is lost or changed, files already stored cannot be decrypted. They expire after 24 hours anyway.

## Development

```bash
cd odin-worker

# Copy the example config and fill in your values
cp wrangler.toml.example wrangler.toml
# (wrangler.toml is gitignored — never commit it)

# Deployed worker: set the key-wrapping secret (32 random bytes, base64url, no padding)
openssl rand -base64 32 | tr '+/' '-_' | tr -d '=\n' | npx wrangler secret put ENCRYPTION_METADATA_KEY

# Local `wrangler dev`: put the same kind of key in a gitignored .dev.vars file
echo "ENCRYPTION_METADATA_KEY=<32-byte-base64url>" > .dev.vars

npm install

# Run tests (uses Miniflare via @cloudflare/vitest-pool-workers)
npm test

# Run locally
npx wrangler dev

# Deploy
npx wrangler deploy
```

`wrangler secret put` sets the secret for the deployed worker only. Local `npx wrangler dev` reads `ENCRYPTION_METADATA_KEY` from `.dev.vars`. Without it, local encrypted uploads fail with `400 invalid encryptionKey`.

## Wrangler bindings (`wrangler.toml.example`)

| Binding | Type | Name |
|---------|------|------|
| `R2_BUCKET` | R2 | your R2 bucket name |
| `KV_METADATA` | KV | your KV namespace id |
| `PUBLIC_URL` | var | your deployed worker URL |
| `ENCRYPTION_METADATA_KEY` | secret | Not in `wrangler.toml`. Set with `npx wrangler secret put ENCRYPTION_METADATA_KEY`. Never commit it |

Tests use a fixed test key from `vitest.config.ts`. Never reuse it in production.

## Expiry model

Files expire after **24 hours**:

1. KV metadata TTL = 24h (logical expiry — info/download return 404 after this)
2. KV cleanup entry TTL = 48h (safety net)
3. Hourly cron deletes R2 objects for entries past their `expiresAt` timestamp

## Directory structure

```
src/
├── index.ts          # Router + scheduled handler export
├── types.ts          # Env interface
├── cron.ts           # Hourly cleanup logic
├── handlers/
│   ├── config.ts
│   ├── upload.ts
│   ├── info.ts
│   ├── download.ts
│   ├── redirect.ts   # /d/:token stub, returns 404
│   └── delete.ts
└── lib/
    ├── keywrap.ts    # Wrap/unwrap container keys with ENCRYPTION_METADATA_KEY
    ├── encrypted_container.ts  # ODINENC2 decrypt
    ├── kv.ts         # KV helpers (metadata + cleanup entries)
    ├── token.ts      # Token generation + 8-char code validation
    ├── zip.ts        # fflate-based zip for multi-file uploads
    └── response.ts   # jsonError helper
src/__tests__/
└── *.test.ts         # vitest + @cloudflare/vitest-pool-workers
```
