---
name: verify-odin
description: Prove an Odin change works end to end - run the gates, start a local worker with wrangler dev, round-trip a file through the CLI and compare it byte for byte, drive the Flutter app on the iOS simulator and the receive page in simulator Safari with the T3 device tools, and drive the Android emulator on the Windows laptop. Use when the user says "verify odin", "prove it works", "test odin end to end", or wants evidence that an Odin app, CLI or worker change behaves on a real client.
---

# Verify Odin

Pick the layers the change touches; finish with the cheapest proof that would fail if the change were
broken. Every command here ran on the Mac on 2026-12-15 unless it says "unverified".

| Change | Minimum proof |
|---|---|
| `odin-worker/` | gates (worker) + local worker + CLI round trip + `tool/release/smoke.sh` against it |
| `packages/odin_core` or `packages/odin_cli` | gates (cli) + CLI round trip with a freshly compiled binary |
| `lib/` (app) | gates (app) + iOS simulator run; Android emulator if the change is Android-specific |
| `odin-worker/public/` (receive page) | local worker + receive page in simulator Safari |

Run from the repo root. Use `fvm flutter` / `fvm dart`, never bare `flutter` / `dart`.

## 1. Gates

```sh
make check                                           # format-check + analyze + flutter test
make cli-test                                        # odin_core
(cd packages/odin_cli && fvm dart test)              # CLI
(cd odin-worker && npx tsc --noEmit && npx vitest run)
```

The worker gate takes seconds (80 tests). Full Flutter suites are heavy on this Mac: use `fvm flutter test -j 2`
for a targeted run, and send long suites to Boat.

## 2. Local worker

A temp config built from `wrangler.toml.example`, a throwaway `UPLOAD_TOKEN_KEY`, and state under /tmp,
so nothing touches production or the gitignored `wrangler.toml`:

```sh
R=$(pwd); T=/tmp/odin-verify; rm -rf "$T"; mkdir -p "$T/home" "$T/out"
sed -E -e '/^routes = /d' \
  -e "s|^main = .*|main = \"$R/odin-worker/src/index.ts\"|" \
  -e "s|^directory = .*|directory = \"$R/odin-worker/public\"|" \
  -e 's/<your-[a-z0-9-]+>/odin-local/g' \
  odin-worker/wrangler.toml.example > "$T/wrangler.toml"
printf 'UPLOAD_TOKEN_KEY=%s\n' "$(openssl rand -base64 32)" > "$T/.dev.vars"   # read from beside the config
(cd odin-worker && npx wrangler dev -c "$T/wrangler.toml" --persist-to "$T/state" --ip 127.0.0.1 --port 8787)
```

Run `wrangler dev` in the background, then wait for `curl -sf http://127.0.0.1:8787/api/v3/config`.
`SMOKE_SKIP_ASSETLINKS=1 tool/release/smoke.sh http://127.0.0.1:8787` checks config and the receive page
headers. Locally `assetlinks.json` is 404, because `ANDROID_CERT_SHA256` is empty in the example. Stop it
with `pkill -f "wrangler dev -c $T/wrangler.toml"`.

The placeholder substitution matters: wrangler refuses to start with `<your-r2-bucket-name>`.

## 3. CLI round trip

Compile to /tmp (`packages/odin_cli/build/` is not gitignored), and point `HOME` at a temp folder so the
real `~/.odin/pending_uploads.json` is never touched:

```sh
(cd packages/odin_cli && fvm dart pub get && fvm dart build cli -t bin/odin.dart -o "$T/odin-cli")
ODIN="$T/odin-cli/bundle/bin/odin"
head -c 3000000 /dev/urandom > "$T/in.bin"
HOME="$T/home" "$ODIN" --api-url http://127.0.0.1:8787/ upload "$T/in.bin" --json > "$T/up.json"
LINK=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["link"])' "$T/up.json")
HOME="$T/home" "$ODIN" --api-url http://127.0.0.1:8787/ download "$LINK" -o "$T/out" --json
cmp "$T/in.bin" "$T/out/in.bin" && echo ROUNDTRIP_OK
```

`up.json` also has `code` (the typed `<ID>-SSSS-...` form): download it the same way to test typed codes.
For multi-part uploads use a file above 8,388,736 bytes (one part); for the free-tier cap, above 100 MiB.

## 4. iOS simulator

```sh
UDID=$(sim-slot acquire)                      # never create or clone a simulator
printf 'API_URL=http://127.0.0.1:8787/\n' > .env   # the simulator shares the Mac's loopback
fvm flutter build ios --simulator --debug
xcrun simctl install "$UDID" build/ios/iphonesimulator/Runner.app
```

Test files for the picker go in the simulator's Files storage ("On My iPhone"), the
`group.com.apple.FileProvider.LocalStorage` app group:

```sh
FPS=$(find ~/Library/Developer/CoreSimulator/Devices/$UDID/data/Containers/Shared/AppGroup \
  -maxdepth 2 -type d -name 'File Provider Storage' | head -1)
cp "$T/in.bin" "$FPS/"
```

If `FPS` is empty, the Files app has not run on that simulator since its reset: open it once with the
device tools, then look again.

Drive the app with the T3 device tools only (load them with ToolSearch
`select:mcp__t3-code__device_list,mcp__t3-code__device_open,mcp__t3-code__device_screenshot,mcp__t3-code__device_close`):
`device_list`, then `device_open` with the host and `$UDID`, then the bound `agent-device` command for
`open com.hash.odin`, taps, text entry and screenshots. Never drive it with `simctl`, `idb` or scripts.

- **Send:** pick `in.bin` from On My iPhone, upload, read the link from the success screen, then download
  it with the CLI (section 3) and `cmp`.
- **Receive:** upload with the CLI, type `code` from `up.json` on the Download page, then compare:
  `cmp "$T/in.bin" "$(xcrun simctl get_app_container "$UDID" com.hash.odin data)/Documents/in.bin"`
  (the app saves to its Documents folder on iOS).

When done, even on failure:

```sh
: > .env                                        # never leave a local API_URL: a release would ship it
sim-slot release "$UDID"
git status --short
```

Revert only what the Flutter tool rewrote (`git checkout -- <file>` for `analysis_options.yaml`,
`android/gradle.properties` and the iOS SwiftPM files), never your own edits.

## 5. Receive page in simulator Safari

With the local worker up, open the link from `up.json` in Safari through the bound `agent-device`
command (`http://127.0.0.1:8787/d/<ID>#<SECRET>`). Check the manifest preview, then Download. Safari has
no `showSaveFilePicker`, so the page decrypts into memory and saves a Blob (up to 250 MiB). A wrong secret
must show the error state, not a download.

## 6. Android emulator (Windows laptop only)

The Mac has no Android emulator pool; this runs on `rog-strix-ak` (hand it to a thread there). Unverified
from the Mac; the commands follow the laptop's `emu-slot` rules:

```sh
SERIAL=$(emu-slot acquire)                         # Pool_1 = emulator-5554, Pool_2 = emulator-5556
# run the local worker on the laptop (section 2), then let the emulator reach it on its own loopback:
adb -s "$SERIAL" reverse tcp:8787 tcp:8787
printf 'API_URL=http://127.0.0.1:8787/\n' > .env
fvm flutter build apk --debug && adb -s "$SERIAL" install -r build/app/outputs/flutter-apk/app-debug.apk
adb -s "$SERIAL" push "$T/in.bin" /sdcard/Download/in.bin
```

Drive it with `device_open` (the laptop's host id and `$SERIAL`) and the bound `agent-device` command.
Received files land in `/sdcard/Android/data/com.odin.odin/files/`
(`adb -s "$SERIAL" pull` it and `cmp`). Debug builds are signed with the debug key, which is not in
`assetlinks.json`, so `/d/` App Links do not verify on them. Then:

```sh
emu-slot release "$SERIAL"; (cd android && ./gradlew --stop); : > .env
```

Use `JAVA_HOME` (Android Studio's `jbr`) on the laptop; the `java` on PATH there is broken.

## Pitfalls already hit

- **Flutter rewrites tracked files.** `flutter build`, `pub get` and `run` touch `analysis_options.yaml`,
  `android/gradle.properties` and the iOS SwiftPM files. Revert them before you commit.
- **Gradle daemons.** After any Gradle run (even `--config-only`), `(cd android && ./gradlew --stop)`.
  The idle daemons hold about 3 GB and pushed this Mac's swap to 93%.
- **Stale CLI binary.** The compiled `odin` embeds `odin_core`. After any core change, compile again
  before the round trip, or you test the old code.
- **Safari keeps the old JS on a same-document navigation.** Changing only the `#secret` part of the URL
  does not reload `receive.js`. After a worker or page change, load a fresh URL or reload the tab.
- **`.env` is an asset.** It must exist for `flutter test`/`build` (`make get` creates it empty). A local
  `API_URL` left in it ships in a release build; `make release-preflight` refuses it.
