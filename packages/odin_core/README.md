# odin_core

Pure Dart client for the Odin v3 API, shared by the Flutter app and the CLI.

## What it provides

- `odin_v3.dart`: the codec. HKDF-SHA256 keys from the share secret and a
  per-upload salt, a STREAM payload over AES-256-GCM in 1 MiB chunks, and a
  sealed manifest (name, size, file list).
- `share_code.dart`: the share code. An 8-symbol id (made by the server) and a
  20-symbol secret (made on the sender's device), as a link
  (`https://odin.prismwalls.com/d/<ID>#<SECRET>`) or a typed code
  (`K7QM3XPA-7XK2-QF9M-PR4T-W8ZD-H3NV`).
- `OdinRepository`:
  - `prepareUpload` zips several inputs or a folder (STORE, no compression)
    and makes the secret and salt.
  - `runUpload` encrypts and sends 8 MiB parts, 3 at a time, and resumes from
    a persisted `UploadJob`.
  - `abortUpload` deletes an in-progress upload on the server and removes its
    temp zip.
  - `fetchInfo` decrypts the manifest.
  - `download` streams and decrypts to `<name>.<ID>.odin-part`, resumes with
    `Range`, and extracts archives safely.
  - `delete`, `fetchConfig`, and `close` (releases the underlying HTTP client).
- `Result<S, F>` with `OdinFailure` (an `OdinFailureReason` plus a message).
  Repository methods never throw.

## Encryption

Encryption is end-to-end. The secret never leaves the sender's device except
inside the link or code the sender shares. The server stores only ciphertext,
the salt and the sealed manifest, so it cannot read file contents or names. It
does see the ciphertext size, which is close to the plaintext size. The link's
secret is in the URL fragment, which browsers do not send to the server.

A wrong secret fails the manifest's authentication tag (`wrongCode`). An
unknown or expired id is a 404 (`notFound`).

## Tests

```bash
fvm dart test
```

`test/fake_worker.dart` is an in-memory loopback fake of the v3 worker routes.
