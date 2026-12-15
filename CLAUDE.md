# CLAUDE.md

Guidance for coding agents working in this repo.

## What this is

Odin is an open-source file sharing app. It has three parts:

- A Flutter app (Android, iOS, macOS, Windows, Linux, Web).
- A Dart CLI (`packages/odin_cli`).
- A Cloudflare Workers backend (`odin-worker/`).

A user uploads files and gets an 8-character token. Anyone with the token can download the files. No account is needed. Multiple files or folders are zipped first. Files expire after 24 hours. Max upload is 100 MB (`lib/constants/sharing_policy.dart`, and `MAX_BYTES` in `odin-worker/src/handlers/upload.ts`; keep them in sync).

## Flutter / Dart rule

Always use `fvm flutter` and `fvm dart`. Never bare `flutter` or `dart`. The version is pinned in `.fvmrc`.

## Repo layout

```
lib/                 Flutter app
packages/odin_core/  Shared Dart library (app + CLI): crypto container, share token,
                     upload preparation, OdinRepository contract, Result<S,F>, models
packages/odin_cli/   CLI (bin/odin.dart)
odin-worker/         Cloudflare Workers backend (TypeScript)
```

`odin_core` is a path dependency.

## Backend (`odin-worker/`)

- Cloudflare Workers. R2 stores file blobs. KV stores metadata.
- Routes are in `src/index.ts`:
  - `POST /api/v1/file/upload/`
  - `GET /api/v1/file/info/`
  - `GET /api/v1/file/download/`
  - `GET /api/v1/config/`
  - `GET|DELETE /delete/:token?secret=...`
  - `GET /d/:token` returns 404. Dynamic Links (`getodin.page.link`) are gone and share links are not implemented.
- Expiry: KV TTL of 24h, plus an hourly cron that deletes expired R2 objects.
- `ENCRYPTION_METADATA_KEY` is a secret. Set it with `npx wrangler secret put ENCRYPTION_METADATA_KEY`. Never commit it or put it in `wrangler.toml` (use gitignored `.dev.vars` for local `wrangler dev`).
- `odin-worker/wrangler.toml` is gitignored and not tracked. Copy `wrangler.toml.example` to create it.
- Tests: `cd odin-worker && npm test` (configured directly in `vitest.config.ts`; does not require `wrangler.toml`).

## Encryption

Code: `packages/odin_core/lib/src/crypto_container.dart`.

- The client encrypts with AES-256-GCM (`cryptography` package). The key is 32 random bytes. The file is stored as an `ODINENC2` container with a JSON manifest.
- The client sends the key to the server in the upload request. The server wraps it with `ENCRYPTION_METADATA_KEY` and stores it in KV.
- On download, the server unwraps the key and decrypts (`odin-worker/src/handlers/download.ts`). The client receives plaintext.
- The client has no decryption path; changing the worker to return ciphertext would break clients, and the CLI's `--require-encrypted` flag fails against this worker.

This is encryption at rest. It is not end-to-end. The server can read every file. Do not describe it as end-to-end in code, docs or UI copy.

The token is only the 8-character file code. It does not carry a key.

## App architecture

```
lib/
  amenities/   Device capabilities: app info, auth, connectivity, device info
  booters/     Boot sequence (BooterService, AmenitiesBooter, ConfigBooter)
  constants/   Colors, theme, sizes, images, sharing policy
  model/       App DTOs (Config, EncryptedFile)
  pages/       Home, Upload, Download (each has widgets/)
  painters/    Custom painters
  providers/   BooterNotifier, FileNotifier, OdinNotifier
  router/      auto_route (router.gr.dart is generated)
  services/    Locator, environment, file picker, toast, storage, booter, logger
  utilities/   byte_formatter, debounce, mobile_a11y, networking, responsive, persistent_storage
  widgets/     Shared UI
```

### DI (`lib/services/locator.dart`, GetIt)

- Singletons: `AppRouter`, `OdinNotifier`, `BooterNotifier`.
- Lazy singletons: `EnvironmentService`, `FileService`, `ToastService`, `core.OdinStorage` (impl: `OdinStorageImpl`), `OColor`, `OTheme`.

Use `locator<T>()`.

### State

- `OdinNotifier` (`ChangeNotifier`) owns upload, download, progress, cancellation, API status streams, config fetch and pending uploads. It builds a `core.OdinRepository` and calls the worker through it.
- `BooterNotifier` owns the boot lifecycle.
- `FileNotifier` exists in `lib/providers/` but is unregistered and unused.

### Boot

`main()` calls `setupLocator()`, which eagerly creates `BooterNotifier` and starts `BooterService.bootUp()` asynchronously (`AmenitiesBooter`, then `ConfigBooter` to initialize `OdinStorage`, refresh pending uploads and fetch remote `Config`). `main()` then awaits `EnvironmentService.init()` and calls `runApp()` immediately without waiting for `AppBootStatus.booted`.

### Environment

`.env` is a declared asset, so the file must exist; `make get` creates an empty one. Empty keys fall back to these defaults:

```
API_URL=https://getodin.com/
API_VERSION=v1
SUCCESSFUL_STATUS_CODE=200
```

To point at your own worker, set `API_URL` in `.env`.

### Routes

`/` HomePage, `/upload` UploadPage (takes `List<File>`), `/download` DownloadPage. Run `make codegen` after changing routes (`lib/model/config.dart` uses hand-written JSON serialization, not codegen).

### Desktop

`bitsdojo_window` sets up the window on Windows and macOS (min and initial size 720x512). Linux uses its native GTK runner (1280x720).

## Commands

Run from the repo root.

```bash
make get             # create empty .env if missing + fvm flutter pub get
make run             # DEVICE=linux or ARGS='-d chrome'
make analyze         # fvm flutter analyze --no-fatal-infos
make test            # fvm flutter test
make format          # fvm dart format lib test
make format-check
make fix             # dart fix --apply
make check           # format-check + analyze + test
make codegen         # build_runner (auto_route)
make clean

make build-apk-debug | build-apk-release | build-apk-split-release | build-aab-release
make build-linux-debug | build-linux-release | build-macos | build-windows
make icons | splash

make cli-get | cli-analyze | cli-test
make cli-run ARGS='upload ./file.txt'
make cli-compile
```

Worker:

```bash
cd odin-worker
npm install
npm test
npx wrangler dev
npx wrangler deploy
```

## Android release signing

Release builds fail without `android/key.properties`. There is no debug-key fallback. `make android-keystore` creates a keystore (gitignored). Then copy `android/key.properties.example` to `android/key.properties` and fill in your passwords.

## Tests

- `test/widget_test.dart`: Flutter app test.
- `packages/odin_core/test/`: core tests (`make cli-test`).
- `odin-worker/src/__tests__/`: worker tests (`npm test`).

Tests must not depend on external network, `.env` values or platform channels (`fvm flutter test` still requires the empty `.env` asset file created by `make get`; `odin_core` tests use a local loopback HTTP server).

## Git and PRs

```bash
git checkout -b feat/<description>   # or fix/<description>
git add <specific files>             # never git add -A or .
git commit -m "type: description"
git push origin HEAD
gh pr create --title "type: description" --body "..."
```

Never force push to main.
