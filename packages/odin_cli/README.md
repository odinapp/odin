# odin_cli

Terminal client for Odin uploads and downloads.

## Highlights

- Uses `odin_core`, so it encrypts and decrypts exactly as the app does.
- Full-screen TUI (`dart_tui`) for interactive upload and download.
- Headless mode for CI, scripts and non-interactive terminals.
- Files are encrypted end-to-end on this device. The server never sees the
  secret, file names or contents.
- Downloads accept a link or the 5 words.

## Setup

```bash
cd packages/odin_cli
fvm dart pub get

# Optional: build a standalone CLI bundle (executable + native crypto library)
fvm dart build cli -t bin/odin.dart -o build/odin
./build/odin/bundle/bin/odin --version
```

## Usage

```bash
# TUI mode (if the terminal is interactive; pass --no-tui to force headless mode)
fvm dart run bin/odin.dart

# Headless upload (files and/or folders)
fvm dart run bin/odin.dart upload ./file1.txt ./file2.txt
fvm dart run bin/odin.dart upload ./my-folder --expiry-days 1

# Headless download, by link or the 5 words (quotes are optional)
fvm dart run bin/odin.dart download 'https://odin.prismwalls.com/d/#tiger-taco-squad-bunch-latch' -o ./downloads
fvm dart run bin/odin.dart download tiger taco squad bunch latch -o ./downloads

# Help and version
fvm dart run bin/odin.dart help upload      # or: upload --help
fvm dart run bin/odin.dart --version

# JSON output for scripts (--json works before or after the subcommand)
fvm dart run bin/odin.dart upload ./file.txt --json
fvm dart run bin/odin.dart --json upload ./file.txt
```

Upload:

- Several inputs, or any folder, are zipped first (STORE, no compression).
- On success it prints the link (`<API_URL host>/d/#<5-WORDS>`) and the 5 words
  (`tiger taco squad bunch latch`). Both carry the secret, so share them only
  with the recipient. On a terminal the lines are labeled `Link:`, `Words:` and
  `Expires:`. When piped, it prints just the link and the words, one per line.
- Progress shows speed and time left. A zip step prints `Preparing (zipping)…`
  first. When stderr is not a terminal, it prints one plain line every 10 s.
- `--expiry-days` must be allowed by your tier; the free tier allows `1`.
- A headless upload that fails is deleted on the server. It does not resume.

Download:

- An archive is extracted into a folder next to it. Entries that would land
  outside that folder are rejected.
- If a download stops, run the same command again: it resumes from the
  `.odin-part` file. The CLI says so when it stops after Ctrl+C or a network error.

## Environment

Optional. Unset values use the defaults below.

```bash
export API_URL=https://odin.prismwalls.com/   # default
export API_VERSION=v3                          # default
```

Merge order with `--env-file /path/to/.env`: values from the file apply first,
then shell variables override them. `--api-url` and `--api-version` override
both.

## Headless output

Passing a subcommand, `--no-tui`, or running without an interactive terminal
uses headless/plain output. `--json` works either before or after the
subcommand (`odin upload ./file.txt --json` or `odin --json upload ./file.txt`).

- `upload` prints the link and then the words (see Upload). With `--json`:
  `{link, code, id, ownerSecret, expiresAt}`.
- `download` prints the saved path. With `--json`:
  `{path, name, size, extracted, fileCount}`.
- Failures print a short message to stderr (with `--json`: `{error, message}`)
  and exit non-zero.

Exit codes:

| Code | Meaning |
| ---- | ------- |
| 0 | Done |
| 1 | Other failure (the server's own message is shown) |
| 2 | Couldn't reach Odin (no network, timeout) |
| 3 | Not found or expired |
| 4 | Too large for your plan |
| 64 | Unknown command or bad input |
| 66 | Upload couldn't start (for example, too many files) |
| 130 | Stopped (Ctrl+C) |

## Pending uploads

Successful uploads are added to `~/.odin/pending_uploads.json`, with the code
and the owner secret (stored with owner-only `0600` permissions on Unix
systems). The TUI's main menu shows **Pending uploads** when the
list has entries that have not expired. On that screen, **`c`** copies the
highlighted link (OSC 52) and **`d`** deletes the upload on the server with
its owner secret and removes it from the file. `--no-color` uses a solid fill
for progress instead of a gradient.

## TUI keys

- `↑/↓` or `j/k`: navigate (including the pending-uploads list)
- `enter`: select or open; on the main menu, choose Upload, Download, Pending uploads or Quit
- `e`: on the upload confirm screen, change how long the link lasts (1, 7 or 30 days; your plan decides which the server accepts)
- `d`: on the pending-uploads list, delete the highlighted upload on the server; during upload file pick, continue
- `c`: clear selected upload paths on the upload pick screen; after an upload, copy the link; on the pending-uploads list, copy the highlighted link
- `→` (right arrow) at the **end** of the download field: paste the first line of the clipboard (a link or the 5 words)
- `s`: upload flow = add current directory, download flow = choose output directory
- `esc`: back/cancel
- `?`: toggle help (does not intercept typing in the download link/code field)
- `q` or `ctrl+c`: quit (`q` does not intercept typing in the download link/code field; use `ctrl+c` to quit from the text input)
