# Odin v3 spec: end-to-end encryption and 5 GB transport (Phases 1 and 2)

Status: approved 2026-12-15 (decision A: 100-bit secret; decision B: resume on reopen, foreground service in Phase 4). This merges two independent designs, from Claude Opus and Gemini 4 Neon. Where they differed, the simpler option was chosen unless the other one removed a real risk.

## Goal

The server never sees a key, a filename, or plaintext. Files up to 5 GB upload and download with constant memory use and can resume. There is one share secret in two forms: a link (or QR code) and a typed code.

## 1. Share code

- Alphabet: Crockford base32 `0123456789ABCDEFGHJKMNPQRSTVWXYZ`. Generate each symbol as `randomByte & 31`, which is unbiased.
- **Id:** 8 symbols (40 bits). The server makes it at init, retrying on a KV collision. It is not secret.
- **Secret:** 20 symbols (100 bits). The sender's device makes it, and it never reaches the server. 
- **Typed code:** `K7QM3XPA-7XK2-QF9M-PR4T-W8ZD-H3NV` (8 + 20 symbols).
- **Link:** `https://odin.prismwalls.com/d/K7QM3XPA#7XK2QF9MPR4TW8ZDH3NV`
- **Parsing:**
  - If the input contains `/d/`, take the id from the path and the secret from the fragment.
  - Otherwise keep only `[0-9A-Za-z]`, uppercase it, map `O→0` and `I/L→1`, and reject `U`. It must then be exactly 28 symbols.
- There is no checksum. A wrong id gives a 404. A wrong secret fails the manifest tag check, and the app shows "code doesn't match".
- **Why 100 bits:**
  - A leaked ciphertext can be attacked offline forever, so the expiry doesn't bound the attack.
  - At an absurd 2^67 guesses/s, 100 bits lasts about 136 years. 80 bits would last about an hour.
  - A per-upload salt prevents attacking many files at once.
  - No slow KDF is needed, so there is no Argon2 in Dart or the browser.

## 2. Keys and container

- `IKM = ASCII(secret)` and `salt` = 16 random bytes, made by the client for each upload.
- `K_manifest = HKDF-SHA256(IKM, salt, "odin/v3/manifest", 32)`
- `K_payload = HKDF-SHA256(IKM, salt, "odin/v3/payload", 32)`
- **Payload:** STREAM over AES-256-GCM, the same construction as age and Tink.
  - Plaintext chunks are 1 MiB. Each one is stored as `ct ‖ tag(16)`.
  - The nonce is `uint88_be(i) ‖ last(1)`. AAD is empty.
  - **There is no header in the blob.** The version and salt live in KV, so every non-final R2 part is exactly the same size, which R2 requires.
- **Decrypt rules:**
  - `ctSize` must equal `ctLen(manifest.size)`, and `manifest.size` is authenticated.
  - The last chunk carries the flag.
  - The last chunk may be empty only when the plaintext is 0 bytes.
  - On any failure, discard all output.
- **What each attack hits:**
  - Truncation: the flag and the size check.
  - Reorder or duplicate: the counter is in the nonce.
  - Swapping chunks across files: each upload has a different key.
  - Swapping manifest and payload: different HKDF info.
- **Manifest:** JSON `{name, size, zipped, fileCount, files[{path,size}], from?, note?}`, sealed as a single final chunk under `K_manifest`. Its ciphertext is at most 64 KiB; the client trims `files[]` to fit and keeps `fileCount` exact. The recipient sanitizes every path.
  - `from` (the sender's name) and `note` are optional strings, added in section 8. Clients ignore keys they don't know, so old apps open new links, and a missing key means the sender left it out.
  - Both are only what the sender typed. The recipient strips control and direction characters, cuts them to 100 and 1000 code points, shows them as plain text, and says that the sender typed the name.

| Constant | Value |
|---|---|
| `CHUNK_PT` / `CHUNK_CT` | 1,048,576 / 1,048,592 |
| `PART_CHUNKS` / `PART_SIZE` | 8 / 8,388,736 (8 MiB parts suit flaky mobile networks) |
| `ctLen(P)` | `P + 16·max(1, ceil(P/CHUNK_PT))` |
| Max parts | 5 GiB = 640 parts; 100 MiB = 13 parts |

## 3. Transport

Every byte goes through the Worker's R2 binding. There are no R2 S3 keys, no CORS, and no new dependency. Each 8 MiB part is far below the 100 MB request-body limit. All v1 routes, the `GET /delete` link, keywrap, server-side decryption, fflate, the cron, the cleanup index and `ENCRYPTION_METADATA_KEY` are deleted.

| Route | Auth | Purpose |
|---|---|---|
| `POST /api/v3/uploads` | `RL_INIT` + tier | Request `{ctSize, expiryDays, salt, manifest}`. Response `{id, ownerSecret, uploadToken, partSize, partCount}` |
| `PUT /api/v3/uploads/:id/parts/:n` | `uploadToken` | Raw part bytes with an exact `Content-Length`. Response `{n, etag}` |
| `POST /api/v3/uploads/:id/complete` | `uploadToken` | `{parts:[{n,etag}]}`. Checks the real size and flips the record to `complete` |
| `DELETE /api/v3/uploads/:id` | `RL_READ` + `ownerSecret` | Aborts an upload or deletes a file. A 404 counts as done |
| `GET /api/v3/files/:id` | `RL_READ` | `{v:3, salt, manifest, ctSize, expiresAt}`. 404 while uploading or after expiry |
| `GET /api/v3/files/:id/payload` | `RL_PART` (section 8) | Streams ciphertext. Supports a single `Range`. `no-store` |
| `GET /d/:id` + `/.well-known/assetlinks.json` | none | Static receive page and Android App Links |
| `GET /api/v3/config` | none | Tiers, chunk and part size |

- **`uploadToken`** (from the peer design) is a stateless HMAC token: `b64url(json{id,r2Key,uploadId,ctSize,partCount,exp}) "." HMAC-SHA256(UPLOAD_TOKEN_KEY)`. Parts then need **no KV reads**, which removes the read-after-write gap right after init. `UPLOAD_TOKEN_KEY` is the Worker's only secret.
- **`ownerSecret`** is 32 random bytes. KV stores only its SHA-256. It lives as long as the file, so it is used for deletes.
- **Part ↔ chunk mapping.** Part N holds plaintext `[(N-1)·8 MiB, N·8 MiB)`.
  - The client seeks the source file, encrypts 8 chunks and streams them, with about 1 MiB in memory per part and 3 parts in flight.
  - There is no temp file for a single file.
  - A retry rebuilds the same bytes, because the key and counter are the same.
- **Resume after the app is killed.**
  - The client persists `{sourcePath, size, mtime, secret, salt, expiryDays, id, ownerSecret, uploadToken, etags[]}`.
  - On relaunch, if the source's size or mtime changed, it deletes the upload and starts over with a **new secret**. It never re-encrypts different bytes under the old key.
  - Otherwise it PUTs the parts that are missing and then calls complete.
- **Download.** The client streams and re-frames the body into 1 MiB+16 units and decrypts them into `<name>.odin-part`, which is renamed at the end. To resume, it truncates to a chunk boundary and sends `Range`.

## 4. Limits and lifecycle

- **Tier seam:** `odin-worker/src/lib/tier.ts`.
  - `free`: 100 MiB, `[1]` day.
  - `week`: 5 GiB, `[1, 7]` days.
  - `month`: 5 GiB, `[1, 7, 30]` days.
  - `resolveTier()` returns `free` until Phase 3 (RevenueCat). It runs only at init, and the result is stored in the record.
- **Size is checked three times:**
  1. At init, against the declared `ctSize`.
  2. At each part, against the exact `Content-Length`.
  3. At complete, against the real `R2Object.size`. A mismatch deletes the upload and returns 422.
- **Expiry.**
  - KV `expiration` decides access exactly. An uploading record has a 24h TTL, and a complete one has `now + expiryDays`.
  - R2 lifecycle rules delete the bytes: keys go under `d1/`, `d7/` or `d30/` and expire after 2, 8 or 31 days, and incomplete multipart uploads are aborted after 1 day. A catch-all rule deletes any other key after 31 days.
  - **There is no cron.**
  - `odin-worker/r2-lifecycle.json` is applied once with `wrangler r2 bucket lifecycle set`. The README and the slice 3 check include that step.
- **Idempotency.**
  - A repeated PUT of a part overwrites it with the same bytes.
  - A repeated complete returns 200.
  - If R2 completed but the KV write failed, complete checks `head()` and finishes the job.
  - A complete that loses a race to another complete also finds the object with `head()` and returns 200.
  - Init and complete require `Content-Length` and take at most 128 KiB of JSON.
  - A lost init response leaves an orphan, which the 1-day abort rule cleans up.
- **Abuse floor:**
  - Workers rate-limit bindings keyed by IP (/64 for IPv6): `RL_INIT` 5/min, `RL_READ` 60/min, returning 429 with `Retry-After`.
  - Content can't be scanned, so takedowns are by id.
  - This needs Workers Paid ($5/mo).

## 5. Clients

- **`odin_core`:** `share_code.dart` replaces `share_token.dart`, and `odin_v3.dart` replaces `crypto_container.dart`. API: `encryptPart` (takes a `File` and opens its own handle, so parts can run in parallel), `decryptPayload`, `seal/openManifest`, `ctLen`, and `V3Keys.derive`. It stays pure Dart, using `AesGcm` through `Cryptography.instance`.
- **Speed (measured):** pure-Dart AES-GCM ran at about 18.6 MiB/s on Apple Silicon. The estimate for mid-range Android is 4 to 6 MiB/s, which is too slow. The app adds `cryptography_flutter`, which uses the platform's hardware AES.
  - **Gate:** at least 40 MiB/s on a real mid-range device.
  - **Fallback 1:** `package:webcrypto` (BoringSSL through FFI) in an isolate.
  - **Fallback 2:** encrypt parts in parallel with `Isolate.run`.
- **Zip:** multi-file uploads use STORE (no compression). The temp zip is kept until complete or abort, because resume needs it.
- **Extraction:** it streams from the file instead of reading it into memory. It also fixes an **existing zip-slip bug**: `p.join` with an absolute entry path escapes the output folder. The fix is to require `p.isWithin(outDir, …)`.
- **CLI:** pure Dart. It drops `--no-encrypt` and `--require-encrypted`.
- **Receive page:** `public/receive.html` and `public/odin-v3.js` (plain ES module, no build step).
  - Chromium desktop and Chrome Android 132+ use `showSaveFilePicker` and stream the full 5 GB.
  - Other browsers use an in-memory Blob with a **250 MiB ceiling** to start (the two designs estimated 100 MiB to 1 GiB; measure in slice 5). Above the ceiling, the page sends people to the app or CLI.
  - Strict CSP, `no-referrer`, and no third-party scripts.
- **Known limit:** the web page's code is served by the server, which is inherent to web E2E. The app and CLI don't have this gap.

## 6. Slices (each ends in a check)

1. **odin_core codec, plus `test/vectors/v3.json`.**
   - Vectors cover sizes 0, 1, 1 MiB, 1 MiB+1 and 8 MiB+5.
   - Negative cases: dropped last chunk, swapped chunks, flipped flag, wrong secret, wrong salt, trailing bytes.
   - Parse cases are included too.
   - Check: `make cli-test`.
2. **JS module `odin-v3.js` + vitest on the same vectors.** Check: `npm test`.
3. **Worker v3.**
   - Delete v1, keywrap, decrypt, fflate and the cron. Add the routes, tier, token, rate limits, lifecycle file and custom domain.
   - Vitest cases: 413 at init, expiry not allowed for the tier, wrong and missing part length, round trip, repeated complete, 422 on size mismatch, 404 while uploading, 206 ranges, delete twice, 429.
   - Check: `npm test` plus `wrangler r2 bucket lifecycle list`.
4. **Repository + CLI with streaming upload and download, resume, the zip-slip fix and STORE zips.**
   - Check: a loopback fake-worker test that kills and resumes a 40 MiB upload.
   - Check: `make cli-run` on 1 GB against `wrangler dev`, then `cmp`.
5. **Receive page + App Links.**
   - Check: a vitest test for the headers.
   - Check: a 1 GiB file uploaded by the CLI and downloaded in Chrome desktop and Chrome Android, then `cmp`.
   - Check: measure the Safari fallback ceiling.
6. **Flutter app.**
   - `cryptography_flutter`, the v3 notifier, link + QR + typed code, `/d/` App Links, tiers in `SharingPolicy`, and `API_URL=https://odin.prismwalls.com/`.
   - Check: `make check`.
   - Check: on a real Android device, at least 40 MiB/s encryption, a 1 GiB upload that is killed and resumed, and a `cmp` of the result.

## 7. Risks

1. Android crypto throughput hasn't been measured on a device. The slice 6 gate decides, and the fallbacks are listed above.
2. A 5 GB source on Android: `file_picker` may copy it into the cache, and multi-file zips double the disk use. There's also no foreground service yet (Phase 4).
3. Nonce reuse if the source changes under the same key. The size and mtime check guards against it, but an edit that keeps the same mtime remains a small residual risk.
4. KV eventual consistency after complete. Info can 404 for about 60s at another location, so clients retry 404s for 90s after complete. The same gap can make complete or delete return 404 right after init at another location, so clients retry those too.
5. The lifecycle rules live outside the code. If they're never applied, bytes are never deleted.
6. The browser fallback ceiling is an estimate until it's measured.

## 8. Sharing features (added 2026-12-29)

### Who sent it

`from` and `note` live only in the sealed manifest, so the server can't read them, and link previews (which the server renders) can't show them. Senders limit them to 40 and 300 characters.

### Did it arrive, and one download only

`ShareState` is a Durable Object, one per upload, named by the record's `r2Key`. KV can't do this: it is eventually consistent, so two people could both take the only download. It deletes itself an hour after the link ends, or with the link.

| Route | Auth | Purpose |
|---|---|---|
| `GET /api/v3/uploads/:id` | `ownerSecret` | `{opened, downloaded}`, two booleans. Empty without the binding |
| `POST /api/v3/files/:id/received` | none | The client saved every byte and every tag passed. 204 |

- **`opened`** is set by `GET /api/v3/files/:id`. A link preview bot only loads `/d/`, so it doesn't count.
- **`downloaded`** is set by `received`, not by the payload request: only the client knows that the file arrived whole. Clients from before this section never send it, so their links stay at "opened". A one-download link is the exception: it also counts as downloaded once every byte was handed out.
- The object never holds an address, a time of opening that anyone can read, a count or a name.

**One download.** The sender adds `once: true` to the init (or single-upload) body. The server refuses it with 400 when `ShareState` isn't bound, and `GET /api/v3/config` says `oneDownload: true` when it is. A client must check that before it sends `once`, because an older server ignores the key and would make a normal link. `GET /api/v3/files/:id` then returns `once: true`.

For such a link the receiving client sends a token (16 to 64 base64url characters) as `X-Odin-Download`. The token is `HMAC-SHA256(device key, id)`. The device key is 32 random bytes that never leave the device, so the token is the same after a restart, and two links can't be tied to one device.

- It goes with every payload request and with `received`.
- The info request goes without it first, because the client can't know yet that the link is for one download. When the answer is 404 `used`, the client asks once more with the token.
- Normal links never see a token.

```
          first payload request        every byte handed out          `received`
  (none) ------------------------> held ---------------------> done -------------> closed
                                    ^ |
                                    +-+ another token, once this one was quiet for 2 minutes
```

- **Parallel ranges** carry the same token, so they are one download.
- **A dropped connection** leaves the claim `held`. The same token goes on at any time. Someone else can take over after 2 quiet minutes, so a person who gives up doesn't use up the link.
- **A lost tail**: bytes the server handed out may not have arrived. In `done` the same token may still ask again.
- **After `received`** the claim is `closed` for everyone, the token is dropped and the server deletes the bytes. Browsers that hand the file to the browser's own download can't know that it was saved, so they don't send it for a one-download link; the bytes then go when the link ends.
- Another token gets 429 `in_use` with `Retry-After` while the claim is held, and 404 `used` after that, from both the info and the payload route. Old clients read these as "wait a minute" and "no longer available", which is right.
- **Clients from before this section** send no token. They all count as one downloader, and after `done` they get 60 seconds to ask again for a lost tail. So two old apps that open the link in the same minute can both get the file.

### Rate limits

`RL_READ` counts opening a link. The payload requests, `received` and the owner's status count against `RL_PART` under their own key, because one download is up to 8 range requests. Without `RL_PART` they count against `RL_READ`, as before.
