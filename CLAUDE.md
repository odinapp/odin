# CLAUDE.md

Guidance for coding agents working in this repo.

## What this is

Odin is an open-source file sharing app. It has three parts:

- A Flutter app (Android, iOS, macOS, Windows, Linux, Web).
- A Dart CLI (`packages/odin_cli`).
- A Cloudflare Workers backend (`odin-worker/`).

A user uploads files and gets a share code. No account is needed. Multiple files or folders are zipped first. The app, CLI, and worker all speak v3, where the code is an 8-symbol id plus a 20-symbol secret that never reaches the server. v4 is in the code but nothing sends it yet (see "v4" below). Size and expiry limits per tier live in `odin-worker/src/lib/tier.ts` (free: 1 GiB, 1 day; weekly: 5 GiB, up to 7 days; monthly and yearly: 5 GiB, up to 30 days). Keep `lib/constants/sharing_policy.dart` in sync.

## Flutter / Dart rule

Always use `fvm flutter` and `fvm dart`. Never bare `flutter` or `dart`. The version is pinned in `.fvmrc` to an exact number, not `stable`: a newer Flutter can need a newer Gradle than the repo has, so raise both together and check an Android build.

## Repo layout

```
lib/                 Flutter app
packages/odin_core/  Shared Dart library (app + CLI): odin_v3.dart codec, share_code.dart
                     (ShareCode), upload_preparation.dart, OdinRepository, Result<S,F>, models
packages/odin_cli/   CLI (bin/odin.dart)
odin-worker/         Cloudflare Workers backend (TypeScript)
tool/release/        Release scripts (preflight, version, worktree, ipa build, smoke); see docs/release.md
docs/release.md      How to release (the /odin-release skill runs it), abuse reports and takedowns
tool/admin/          reports.sh (list reports) and takedown.sh (delete a file), both take --local; stats.sh (anonymous totals)
tool/screens/        run.sh screenshots every phone screen on a booted iOS simulator (fake server) into build/screens/
metadata/            Store listing copy and screenshots (play/, app-store/)
```

`odin_core` is a path dependency.

## Backend (`odin-worker/`)

- Cloudflare Workers, v3 and v4 APIs. R2 stores ciphertext only; `ShareDO` (`src/lib/share_do.ts`), a Durable Object per share, stores the file record, the link status and the one-download claim. KV still serves records from before `ShareDO`, and all records when the `SHARE_DO` binding is missing (`src/lib/share_store.ts`). The worker never sees a key, filename or plaintext.
- Routes are in `src/index.ts`:
  - `POST /api/v3/uploads` (rate limit `RL_INIT`, tier check), `PUT /api/v3/uploads/:id/parts/:n`, `POST /api/v3/uploads/:id/complete` (both `Authorization: Bearer <uploadToken>`), `DELETE /api/v3/uploads/:id` (rate limit `RL_READ`, `Bearer <ownerSecret>`), `GET /api/v3/uploads/:id` (same token) returns `{opened, downloaded}` for the sender.
  - `GET /api/v3/files/:id` (rate limit `RL_READ`), `GET /api/v3/files/:id/payload` (one `Range`) and `POST /api/v3/files/:id/received` (the client saved the files). The last two, and the sender's status, count against `RL_PART` under their own key, because one download is up to 8 requests.
  - `POST /api/v3/reports` (rate limit `RL_INIT`) takes an abuse report `{id, reason, details?, contact?, link?}`, stores it in KV as `report:<id>:<ts>-<rand>` for 90 days (never the IP), and returns 202. If `REPORT_WEBHOOK_URL` is set (Discord or Slack), it pings id, reason and country only.
  - `GET`/`DELETE /api/v3/admin/takedown/:id` needs `Bearer <ADMIN_TAKEDOWN_KEY>` and is 404 without that secret. `tool/admin/takedown.sh` uses it.
  - `GET /api/v3/config` returns only `{tiers, chunkSize, partSize, singleUploadMaxBytes, minAppVersion, oneDownload, v4, v4PartSize, cutThrough, splitKey, oprf}`; the app keeps its UI copy locally.
  - `MIN_APP_VERSION` (optional var, semver) is the forced-update floor. `POST /api/v3/uploads` returns 426 `{error: "update_required", minAppVersion}` for an `X-App-Version` below it. The CLI (`odin-cli/...`) and a missing header are never blocked. The app checks `getConfig()` at boot (`ConfigBooter`) and on a 426, then shows a full-screen `UpdateRequiredPage` (`lib/pages/update/`).
  - `GET /d/:id` serves the browser receive page (`public/receive.{html,css,js}`, static assets with `run_worker_first`). It decrypts in the browser: it streams to disk through `showSaveFilePicker` where that exists, and otherwise uses an in-memory Blob up to 250 MiB.
  - `GET /` serves the front page (`public/home.{html,css,js}`), `GET /terms` the terms of use. All pages share the look in `public/receive.css`. The 3D box behind the front page is `odin-worker/scene/scene.js` (three.js), bundled into `public/scene.js` by `npm run build:scene`: commit the result, deploying does not build it. The page must work without it. The front page also sends files: `public/send.js` zips, encrypts and uploads in the browser with the app's own calls, up to `BROWSER_MAX` (1 GiB) or the free limit if that is lower, always for 1 day. It remembers sent links in `localStorage` until they end. Every file in `public/` must also be in `STATIC_FILES` (`src/handlers/web.ts`).
  - `GET /privacy` serves the privacy policy (`public/privacy.html`) with the receive page's headers; store listings link to it.
  - `GET /.well-known/assetlinks.json` lists `com.odin.odin` with the fingerprints in the `ANDROID_CERT_SHA256` var (comma-separated). Fingerprints are normalized and validated (invalid entries dropped; 404 when none remain).
- Uploads use R2 multipart with fixed parts of `PART_SIZE` = 8,388,736 bytes (`src/lib/v3.ts`). Tiers (size, allowed `expiryDays`) are in `src/lib/tier.ts`; keep `lib/constants/sharing_policy.dart` in sync.
- Expiry: 24 h while uploading, `now + expiryDays` once complete. `ShareDO` checks it on every read, and its alarm deletes the bytes and the record. KV records use KV `expiration`. R2 lifecycle rules in `r2-lifecycle.json` delete what is left; apply them once with `npx wrangler r2 bucket lifecycle set <bucket> --file r2-lifecycle.json`. There is no cron.
- Free limits: `FREE_MAX_BYTES` (unset: 1 GiB) moves the free limit without an app release, because the app reads `tiers.free.maxBytes` from the config at boot. `FREE_DAILY_BYTES` (unset: 10 GiB) is the free allowance per network per UTC day, counted by the `FreeQuota` Durable Object (`src/lib/quota.ts`) under an HMAC of the address and the day. Past it, init returns 429 `{error: "daily_limit"}` (`OdinFailureReason.dailyLimit`). The `FREE_QUOTA` binding (with its `[[migrations]]` entry) and the `METRICS` binding are optional, so a missing one fails silently: a `wrangler.toml` made before 2.4.0 must copy them from `wrangler.toml.example`, or there is no daily allowance and no totals.
- Link status and one-download links: in `ShareDO` (`SHARE_DO` binding, migration `v3`), spec section 8. Older links use `src/lib/share_state.ts` (`SHARE_STATE`, migration `v2`), so keep that binding. Both hold yes or no for opened and downloaded, never who, when, where or how often: the privacy policy promises that. Without either binding the status is empty, `oneDownload` is false in the config, and `once` uploads are refused, so clients must check the config before they send `once`.
- In `ShareDO`, change stored state only inside `serialize()`, and never await R2 in there. Check the generation (`r2Key` or `uploadId`) before you delete anything: a new upload may have taken the id.
- Totals: `src/lib/metrics.ts` writes anonymous counts to Analytics Engine (`METRICS`); read them with `tool/admin/stats.sh`. Never add an address, file id, customer id or exact size: the privacy policy promises that.
- `REPORT_WEBHOOK_URL` is optional; treat it as a secret (`npx wrangler secret put REPORT_WEBHOOK_URL`).
- `REVENUECAT_SECRET_KEY` is optional; without it every upload is free. See "Paid tiers" below.
- `UPLOAD_TOKEN_KEY` is the only required secret. Set it with `npx wrangler secret put UPLOAD_TOKEN_KEY`. Never commit it or put it in `wrangler.toml` (use gitignored `.dev.vars` for local `wrangler dev`).
- `odin-worker/wrangler.toml` is gitignored and not tracked. Copy `wrangler.toml.example` to create it.
- Tests: `cd odin-worker && npm test` (configured directly in `vitest.config.mts`; does not require `wrangler.toml`).

## Encryption (v3, end-to-end)

Spec: `docs/superpowers/specs/2026-12-15-v3-e2e-transport.md`. It is the source of truth.

- The sender's device makes a 100-bit secret. The server never sees it. A share is `https://odin.prismwalls.com/d/<ID>#<SECRET>` or the typed code `<ID>-SSSS-SSSS-SSSS-SSSS-SSSS` (`ShareCode` in `packages/odin_core/lib/src/share_code.dart`).
- HKDF-SHA256 turns the secret and a per-upload salt into a manifest key and a payload key. The payload is STREAM AES-256-GCM in 1 MiB chunks, and each 8 MiB upload part holds whole chunks (`packages/odin_core/lib/src/odin_v3.dart`). The browser codec (both directions) is `odin-worker/public/odin-v3.js`.
- `packages/odin_core/test/vectors/v3.json` pins the format. The Dart tests and `odin-worker/src/__tests__/v3_vectors.test.ts` both check against it. Change the format only by regenerating the vectors (`ODIN_WRITE_VECTORS=1`) and passing both test suites.
- The worker stores and serves only ciphertext. Never add a server-side key or decrypt path.
- Migration status: all spec slices (1 to 6) have landed.
- On Apple platforms `packages/odin_core/hook/build.dart` builds `odin_apple_crypto.swift` (CryptoKit) into the native library; other platforms use `odin_crypto.c`.

### v4 (receive only)

The app, CLI, website and worker can open v4 shares, but no shipped screen or command makes one: nothing calls `OdinV4Repository.uploadV4Extent`. Apps before this can't open them, so raise `MIN_APP_VERSION` and check the CLI before you turn sending on.

- Raw extents (`packages/odin_core/lib/src/raw_extent.dart`): files one after another with offsets in the manifest, no ZIP, so a receiver can save one file. Parts are separate R2 objects of 32 MiB (`odin-worker/src/lib/v4.ts`), readable while later parts still upload.
- Routes are under `/api/v4/shares` (`src/handlers/v4.ts`). With the optional `R2_ACCOUNT_ID`, `R2_BUCKET_NAME`, `R2_ACCESS_KEY_ID` and `R2_SECRET_ACCESS_KEY`, they hand out presigned R2 URLs (`src/lib/sigv4.ts`).
- Split-key links are `/d/<ID>#<22 base64url characters>`: a 128-bit key with no Argon2id step and no code to read out. Word codes can use a P-256 OPRF instead (10 tries per share, `src/lib/oprf.ts`). `test/vectors/v4_split_key.json` pins both.
- `ios/Runner/BackgroundTransferHost.swift` and `lib/services/background_transfer.dart` can hand upload parts to iOS, but no upload uses them yet.

## Paid tiers (Phase 3, RevenueCat)

- Products `odin_pro_monthly`, `odin_pro_yearly` (7-day trial) and `odin_pro_weekly` (no longer sold; Play base plans `p1m`, `p1y`, `p1w`). Monthly and yearly share the `monthly` entitlement. RevenueCat entitlement lookup keys `weekly` and `monthly` map to tiers `week` and `month`; monthly wins.
- App: `lib/services/billing_service.dart`. `RevenueCatBillingService` on iOS and Android (anonymous app user ids, public SDK keys in the file), `NoBillingService` on desktop and web (always free, no billing UI). `ConfigBooter` starts it without blocking. It exposes `currentTier`, `appUserId`, `offerings()`, `purchase()`, `restore()`, `managementUrl`, and the default link duration (`default_expiry_days` in shared preferences, clamped to the tier).
- `OdinNotifier` sends `appUserId` as `customerId` (header `X-Odin-Customer`) only when the tier is paid. Every send stops at "Ready to send" (`lib/pages/upload/widgets/mobile_upload.dart` on phones, `ready_body.dart` elsewhere): files, link duration, Send. Over the free limit, or a longer link, opens the paywall (`lib/pages/pro/paywall_sheet.dart`). Pro links default to 7 days. The mobile home header opens the Odin Pro screen (`lib/pages/pro/pro_page.dart`).
- Worker: `resolveTier` in `src/lib/tier.ts` asks RevenueCat's REST API v2 for the customer's active entitlements (3 s timeout) and caches paid results in KV as `rc:<sha256 of the id>` for up to 300 s. It never caches free and never stores the raw id. When RevenueCat fails and the upload needs a paid tier, init returns 503 `{error: "billing_unavailable"}` with `Retry-After: 30` (`OdinFailureReason.billingUnavailable`).
- Worker vars: `REVENUECAT_PROJECT_ID`, `REVENUECAT_ENTITLEMENT_MONTH`, `REVENUECAT_ENTITLEMENT_WEEK` (values in `wrangler.toml.example`). Secret: `REVENUECAT_SECRET_KEY`, a V2 secret key with read-only customer information access (`npx wrangler secret put REVENUECAT_SECRET_KEY`). Without it every upload is free.

## App architecture

```
lib/
  amenities/   Device capabilities: app info, auth, connectivity, device info
  booters/     Boot sequence (AmenitiesBooter, ConfigBooter)
  constants/   Colors, theme, sizes, images, sharing policy
  design/      The phone design: `Look` tokens, page/button/sheet kit, stickers, parcel cards
  pages/       Home, Upload, Download (each has widgets/), Links (feed, all links, ticket), Pro (paywall, Odin Pro screen)
  painters/    Custom painters
  providers/   BooterNotifier, OdinNotifier
  router/      auto_route (router.gr.dart is generated)
  services/    Locator, environment, file picker, toast, storage, booter, logger, share_intake, transfer_tracker, upload_activity, link_reminders, billing, received_files (names and places only, never a code), photo_library (iOS)
  utilities/   byte_formatter, debounce, mobile_a11y, networking, responsive, persistent_storage
  widgets/     Shared UI
```

### DI (`lib/services/locator.dart`, GetIt)

- Singletons: `AppRouter`, `OdinNotifier`, `BooterNotifier`.
- Lazy singletons: `EnvironmentService`, `FileService`, `ToastService`, `core.OdinStorage` (impl: `OdinStorageImpl`), `BillingService`, `OColor`, `OTheme`.

Use `locator<T>()`.

### State

- `OdinNotifier` (`ChangeNotifier`) owns upload, download, progress, cancellation, API status streams, and pending uploads. It builds a `core.OdinRepository` and calls the worker through it.
- `BooterNotifier` owns the boot lifecycle.
- `OdinNotifier.yourLinks` is what the link lists show: `pendingItems` (still on the server), then links that ended in the last 14 days. An ended link keeps its name, never its code or owner secret.
- `LinkReminders` follows the notifier and schedules one local notification 3 hours before each link ends. The text never names a file, code or link.

### Boot

`main()` calls `FlutterCryptography.enable()` (platform hardware AES-GCM) and `setupLocator()`, ensures `EnvironmentService.init()` is awaited before network calls, and calls `runApp()` immediately without waiting for `AppBootStatus.booted`. `BooterNotifier` starts `BooterService.bootUp()` asynchronously (`AmenitiesBooter`, then `ConfigBooter`, which also awaits `EnvironmentService.init()`, initializes `OdinStorage`, refreshes pending uploads, and resumes unfinished uploads in the background).

### Environment

`.env` is a declared asset, so the file must exist; `make get` creates an empty one. Empty keys fall back to these defaults:

```
API_URL=https://odin.prismwalls.com/
API_VERSION=v3
```

`SUCCESSFUL_STATUS_CODE` (default `200`) is legacy and unused in v3. To point at your own worker, set `API_URL` in `.env`.

### Fonts

Phones use Archivo Expanded (titles) and Onest (text) from `assets/fonts/`, declared in `pubspec.yaml`; use `Look.title` and `Look.text`. Desktop and tablets keep Inter and JetBrains Mono, which ship in `assets/google_fonts/`, and runtime fetching is off. A new weight or family needs its file there (`test/launch_build_test.dart` checks).

### Routes

`/` HomePage, `/upload` UploadPage (takes `List<File>`), `/download` `DownloadPage(initialCode: ...)`. `/d/*` deep links (e.g. Android App Links) are handled via `shareLinkDeepLink` in `lib/router/router.dart`, which opens `DownloadRoute(initialCode: ...)` with the full URI (including `#<SECRET>`) prefilled. Run `make codegen` after changing routes.

### Phone design

Phone layouts (`isMobileLayout`) live in `widgets/mobile_*.dart` and are built from `lib/design/`; desktop and tablets keep their own bodies. Looping motion goes through `Loop`, which rests when the system asks for less motion and in tests (`test/flutter_test_config.dart`). After a visual change run `tool/screens/run.sh` and look at every screen.

### Choosing what to send (phones)

`pickFilesToSend` (`lib/pages/home/home_page.dart`) asks for a source, then shows a page with progress and Cancel until the files are ready. The native side is the `com.odin.odin/picker` channel: `ios/Runner/PickerHost.swift` (photos, videos, folders) and `FolderPicker.kt` (Android folders). Don't swap these for the plugins: `image_picker` can't cancel on iOS and gives an old pick's files to the next one, and `file_picker` returns a folder path that phones don't let Odin read. Copies go to `tmp/picked` (iOS) and `cache/shared` (Android), which `defaultCopyRoots` cleans up.

A 429 on upload init makes `OdinNotifier` wait and try again by itself (`uploadTurnIn` is the countdown). The daily limit does not wait.

### Share menu (iOS)

`ios/ShareExtension/` puts Odin in the share menu, for files, photos and videos only (bundle id `com.hash.odin.ShareExtension`). It copies what was shared into the App Group `group.com.hash.odin` (`ShareInbox.swift`, built into the extension and the app), then opens `odin-share://open`. `ios/Runner/ShareIntakeHost.swift` moves the files to `tmp/shared/` and answers the channel Android uses, so `lib/services/share_intake.dart` serves both.

- Share extensions have no official way to open their app. If iOS refuses, the sheet says to open Odin, which takes waiting files whenever it comes to the front.
- `SceneDelegate` keeps `odin-share` links away from Flutter: its deep linking would close open sheets and change the screen.
- The app takes only finished shares: a folder with a leading dot is still being written.

### Live Activity (iOS)

Uploads only. `lib/services/upload_activity.dart` sends a snapshot every second to `ios/Runner/UploadActivityHost.swift`, which updates the card in `ios/UploadActivity/` (a widget extension, bundle id `com.hash.odin.UploadActivity`, iOS 16.2+).

- A Live Activity gives no background time. On iOS 26+ the host asks for a `BGContinuedProcessingTask`, and iOS draws its own progress card for it next to ours; apps can't hide or restyle that one. Otherwise there are about 30 seconds, then the card says "Paused" and the upload goes on when Odin is opened.
- When the network drops in the background, `OdinNotifier._run` tries the same job again every few seconds for as long as that task runs. In the app, on Android, or without the task, a lost connection ends the run as before.
- If Odin is closed, the card goes stale after about 2 minutes (the soonest iOS does it) and shows "Paused" by itself.
- Never put a share code or link in the card's state.
- `Look` in `UploadActivityWidget.swift` copies the values of `lib/design/design.dart`, and the SVGs in its asset catalog come from `lib/design/sticker_art.dart`: change both.
- Simulators don't run continued processing tasks, so test that on a phone. Slimmed simulators have Live Activities off: `simslim enable <udid> widgets`, then restart SpringBoard.

### App icons

Three free icons (black is the default, violet, stickers), picked on the Odin Pro page. `lib/services/app_icon.dart` names them, `AppDelegate.swift` and `AppIcon.kt` switch them, and `test/app_icon_test.dart` checks that all three agree.

- Edit `tool/icons/*.svg`, then `make icons`. Never edit the PNGs.
- iOS and macOS build the main icon from `assets/appicon/AppIcon.icon` (Icon Composer). The other two are `.appiconset`s in `ios/Runner/Assets.xcassets`.
- Android: one `activity-alias` per icon, all opening `OdinActivity`. The main alias must stay `.MainActivity`, or home screen icons disappear in an update. The switch happens when the user leaves, never during a transfer, because Android closes the app's task when its alias is disabled. Debug and profile builds show a second icon, for `flutter run`.

### Nearby sharing (iPhone to iPhone)

Sends straight to another iPhone, with no server, link or size tier (up to 5 GiB, free). Phone layout on iOS only.

- `packages/odin_core/lib/src/nearby.dart`: `NearbySender` is a small HTTP server on the phone's loopback that answers the worker's two `GET`s with v3 ciphertext, so the receiver uses the ordinary `OdinRepository.download` (resume, checks, unzip). `NearbyPairing` hands over the secret: X25519 with a commitment, and two words both screens show. Nothing about the files leaves before the sender confirms the words. Keep the commitment and the limit on pairings: without them someone in between could search for matching words.
- `ios/Runner/NearbyHost.swift` (channel `com.odin.odin/nearby`, Dart side `lib/services/nearby_host.dart`) finds the phone with Bonjour (`_odin-share._tcp`, also in `NSBonjourServices`) and carries the bytes over peer-to-peer Wi-Fi. Never put a file name in the Bonjour record: it shows only the phone's model.
- Screens: `lib/pages/upload/widgets/nearby_send.dart`, `lib/pages/download/widgets/nearby_receive.dart`. The download runs through `OdinNotifier.downloadNearby`.
- Both apps must stay open. Two simulators on one Mac find each other, but over the Mac's own network, and its firewall drops the transfer unless it lets Runner in. Peer-to-peer Wi-Fi needs two real iPhones.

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
make build-ipa-release   # signed App Store ipa (macOS only)
make build-linux-debug | build-linux-release | build-macos | build-windows
make icons | splash

make cli-get | cli-analyze | cli-test
make cli-run ARGS='upload ./file.txt'
make cli-compile

make release-preflight | release-notes-commits | release-worktree | release-smoke | release-selftest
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

Only run `make android-keystore` before the first Play upload. Once an upload key is published on Google Play, never generate a new keystore: restore the existing upload keystore, because Play rejects updates signed with a different key. See `docs/release.md`.

## Tests

- `test/`: Flutter app tests (`test/widget_test.dart`, `test/share_flow_test.dart`, `test/odin_v3_app_test.dart`, `test/background_and_share_test.dart`, `test/pro_billing_test.dart`, `test/nearby_test.dart`; `make test`).
- `packages/odin_core/test/`: core tests (`make cli-test`).
- `packages/odin_cli/test/`: CLI tests (`cd packages/odin_cli && fvm dart test`).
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
