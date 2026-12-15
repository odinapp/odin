# odin_cli

Terminal client for Odin uploads and downloads.

## Highlights

- Uses `odin_core`, so it encrypts and decrypts exactly as the app does.
- Full-screen TUI (`dart_tui`) for interactive upload and download.
- Headless mode for CI, scripts and non-interactive terminals.
- Files are encrypted end-to-end on this device. The server never sees the
  secret, file names or contents.
- Downloads accept a link or a typed code.

## Setup

```bash
cd packages/odin_cli
fvm dart pub get
```

## Usage

```bash
# TUI mode (if the terminal is interactive; pass --no-tui to force headless mode)
fvm dart run bin/odin.dart

# Headless upload (files and/or folders)
fvm dart run bin/odin.dart upload ./file1.txt ./file2.txt
fvm dart run bin/odin.dart upload ./my-folder --expiry-days 1

# Headless download, by link or typed code
fvm dart run bin/odin.dart download 'https://odin.prismwalls.com/d/K7QM3XPA#7XK2QF9MPR4TW8ZDH3NV' -o ./downloads
fvm dart run bin/odin.dart download K7QM3XPA-7XK2-QF9M-PR4T-W8ZD-H3NV -o ./downloads

# JSON output for scripts (--json works before or after the subcommand)
fvm dart run bin/odin.dart upload ./file.txt --json
fvm dart run bin/odin.dart --json upload ./file.txt
```

Upload:

- Several inputs, or any folder, are zipped first (STORE, no compression).
- On success it prints the link (`<API_URL host>/d/<ID>#<SECRET>`) and the
  typed code (`<ID>-XXXX-XXXX-XXXX-XXXX-XXXX`). Both carry the secret, so share
  them only with the recipient.
- `--expiry-days` must be allowed by your tier; the free tier allows `1`.
- A headless upload that fails is deleted on the server. It does not resume.

Download:

- An archive is extracted into a folder next to it. Entries that would land
  outside that folder are rejected.
- If a download stops, run the same command again: it resumes from the
  `.odin-part` file.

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

- `upload` prints the link and then the typed code. With `--json`:
  `{link, code, id, ownerSecret, expiresAt}`.
- `download` prints the saved path. With `--json`:
  `{path, name, size, extracted, fileCount}`.
- Failures print to stderr (with `--json`: `{error, message}`) and exit
  non-zero.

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
- `d`: on the pending-uploads list, delete the highlighted upload on the server; during upload file pick, continue
- `c`: clear selected upload paths on the upload pick screen; after an upload, copy the link; on the pending-uploads list, copy the highlighted link
- `→` (right arrow) at the **end** of the download field: paste the first line of the clipboard (a link or a code)
- `s`: upload flow = add current directory, download flow = choose output directory
- `esc`: back/cancel
- `?`: toggle help (does not intercept typing in the download link/code field)
- `q` or `ctrl+c`: quit (`q` does not intercept typing in the download link/code field; use `ctrl+c` to quit from the text input)
