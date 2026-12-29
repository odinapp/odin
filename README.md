<h1 align="center"><img src="assets/icon.png" alt="" width="28"> Odin</h1>

<p align="center">Open-source, end-to-end encrypted file sharing. One link, no account.</p>

<p align="center">
<a href="https://play.google.com/store/apps/details?id=com.odin.odin"><img src="https://img.shields.io/badge/Google_Play-Odin-3DDC84?logo=googleplay&logoColor=white" alt="Get it on Google Play"></a>
<a href="https://github.com/odinapp/odin/releases"><img src="https://img.shields.io/github/v/release/odinapp/odin.svg" alt="Latest release"></a>
<a href="https://flutter.dev/"><img src="https://img.shields.io/badge/Flutter-stable-blue?logo=flutter" alt="Flutter"></a>
<a href="LICENSE"><img src="https://img.shields.io/github/license/odinapp/odin.svg" alt="License: GPL-3.0"></a>
</p>

Pick your files. Odin encrypts them on your device and gives you a link, a QR code and 5 short words.
Whoever has them can download the files in the Odin app or in any web browser. Nobody else can open them,
not even the server.

## Get Odin

- **Android:** [Google Play](https://play.google.com/store/apps/details?id=com.odin.odin), or the APK on
  [GitHub Releases](https://github.com/odinapp/odin/releases).
- **iOS:** the [App Store](https://apps.apple.com/app/id6761715226).
- **Any browser:** a link like `https://odin.prismwalls.com/d/#tiger-taco-squad-bunch-latch` opens a page that downloads
  and decrypts the files. The receiver needs nothing installed.
- **Terminal:** the [`odin` CLI](packages/odin_cli).
- **Desktop (macOS, Windows, Linux):** build from source (see below).

## Screenshots

| Home | Ready to send | Sending |
| --- | --- | --- |
| <img src="docs/screenshots/app_1_home.png" width="200" alt="Home screen with a link that has 23 hours left"> | <img src="docs/screenshots/app_2_ready.png" width="200" alt="Three files ready to send, with a choice of how long the link lasts"> | <img src="docs/screenshots/app_3_sending.png" width="200" alt="Upload at 45 percent"> |
| **Share** | **Receive** | **Done** |
| <img src="docs/screenshots/app_4_share.png" width="200" alt="QR code and five words after an upload"> | <img src="docs/screenshots/app_5_receive.png" width="200" alt="Files found, ready to download"> | <img src="docs/screenshots/app_6_done.png" width="200" alt="Download complete"> |

| Tablet | Browser receive page |
| --- | --- |
| <img src="docs/screenshots/tablet_home.png" width="300" alt="Tablet home with Your links"> <img src="docs/screenshots/tablet_share.png" width="300" alt="Tablet share screen"> | <img src="docs/screenshots/web-preview.png" width="180" alt="Receive page in a browser"> <img src="docs/screenshots/web-folder.png" width="180" alt="Receive page showing a folder"> <img src="docs/screenshots/web-wrong.png" width="180" alt="Receive page with a wrong code"> |

## Features

- **End-to-end encrypted.** Files are encrypted on the device with AES-256-GCM before upload. The key comes
  from 5 random words (about 52 bits, stretched with Argon2id so guessing is slow and costly). They are in
  the link after the `#`, so browsers never send them. The server stores only ciphertext and never sees a key, a file name or file contents.
- **Link, QR code or 5 words.** `https://odin.prismwalls.com/d/#tiger-taco-squad-bunch-latch`, a QR code of
  that link, or the words to read out.
- **No account.** No sign-up, no ads, no tracking. The server keeps anonymous totals only (see the
  [privacy policy](https://odin.prismwalls.com/privacy)).
- **Many files at once.** Several files (or a folder, on a computer) are zipped into one share. The receiver sees the name,
  size and file list before downloading.
- **Resumable.** Interrupted uploads and downloads continue where they stopped.
- **Expiry and delete.** Free shares hold up to 1 GB and expire after 24 hours. Delete them sooner from
  "Your links".
- **In the share menu.** On Android and iPhone, share photos or files from any app straight into Odin.
- **Android extras.** Transfers keep going in the background with a progress notification, and Odin links
  open in the app.
- **iPhone Live Activity.** An upload shows on the Lock Screen and in the Dynamic Island. On iOS 26 and
  later it keeps going after you leave Odin; before that, iOS pauses it after about 30 seconds and it goes
  on when you come back.
- **Open source.** The app, the CLI and the backend are all in this repo.

Odin Pro, a subscription in the iOS and Android apps, sends up to 5 GB with links that last up to 30 days.

## How it works

The sender's device makes a random secret and a salt, derives the keys with HKDF-SHA256, and encrypts the
payload in 1 MiB AES-256-GCM chunks. The upload goes to a Cloudflare Worker in 8 MiB parts and is stored in
R2. The worker keeps a small record (size, expiry, the salt, the encrypted file list and a hash of the
delete token) and serves the ciphertext back to anyone with the ID. Only someone with the secret can
decrypt it. The format is specified in
[`docs/superpowers/specs/2026-12-15-v3-e2e-transport.md`](docs/superpowers/specs/2026-12-15-v3-e2e-transport.md)
and pinned by test vectors. Privacy policy: <https://odin.prismwalls.com/privacy>.

## Repository

| Path | What |
| --- | --- |
| [`lib/`](lib) | Flutter app (Android, iOS, macOS, Windows, Linux) |
| [`packages/odin_core/`](packages/odin_core) | Shared Dart client: encryption, share codes, upload and download |
| [`packages/odin_cli/`](packages/odin_cli) | Terminal client with a TUI and a headless mode |
| [`odin-worker/`](odin-worker) | Cloudflare Workers backend and the website: send up to 1 GB, and receive |
| [`metadata/`](metadata) | Store listing text and screenshots |
| [`docs/release.md`](docs/release.md) | How releases are made |

## Build from source

Install [FVM](https://fvm.app/). The Flutter version is pinned in `.fvmrc`; always use `fvm flutter` and
`fvm dart`.

```shell
git clone https://github.com/odinapp/odin.git
cd odin
fvm install
make get        # creates an empty .env and runs pub get
make run        # or: make run DEVICE=macos / ARGS='-d chrome'
make check      # format check, analyze, tests
```

An empty `.env` uses the public backend at `https://odin.prismwalls.com/`. To use your own, deploy
[`odin-worker/`](odin-worker) and set `API_URL=https://<your-worker>/` in `.env` (it is gitignored).

Android release builds need your own signing key (`make android-keystore`, then
`android/key.properties`). The [Makefile](Makefile) has the build targets, for example
`make build-apk-release`, `make build-linux-release` or `make build-macos`. Linux builds need the
[Flutter Linux prerequisites](https://docs.flutter.dev/platform-integration/linux/setup).

## Roadmap

- [x] End-to-end encryption with links, QR codes and typed codes
- [x] Browser receive page that decrypts locally
- [x] Resumable multipart uploads and downloads in the app and CLI
- [x] Android share target and background transfers
- [x] Paid tiers: 5 GB uploads, 7 and 30 day expiry
- [x] iOS App Store release
- [x] Send files and folders from the browser, up to 1 GB

Ideas and bugs: [open an issue](https://github.com/odinapp/odin/issues).

## Contributing

Pull requests are welcome. Read [`CLAUDE.md`](CLAUDE.md) for the layout, commands and rules (the same
guide the coding agents use), run `make check` and `make cli-test`, and keep the worker tests passing
(`cd odin-worker && npm test`).

## License

GPL-3.0. See [`LICENSE`](LICENSE).

<a href="https://github.com/odinapp/odin/graphs/contributors">
  <img src="https://contributors-img.web.app/image?repo=odinapp/odin" alt="Contributors">
</a>
