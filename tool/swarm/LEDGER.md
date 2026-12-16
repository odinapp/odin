# Swarm ledger

Run on 2026-12-16 against `wrangler dev --local` (Miniflare R2/KV) on 127.0.0.1 only. Boat had no free
time, so it ran on the Mac with concurrency capped at 6 per process. How to run: [README.md](README.md).

## Totals (final pass, on the fixed build)

| Part | Result |
|---|---|
| Honest `odin_core` bots | 1,774 uploads, **10,846 files**, 503,772,038 bytes, every download sha256-verified; 0 failures |
| Hostile HTTP (`hostile.mjs`) | 141/141 checks passed (includes a 300-upload flood, byte-identical) |
| Hostile shares (`hostile_receiver.dart`) | 67/67 checks passed |
| CLI (`cli_bot.mjs`) | 300/300 transfers, 1,785 files, 26,919,823 bytes verified; 24/24 hostile-input checks |
| Resume after SIGKILL (`resume_bot.dart`) | 29/29 checks (5 upload kills, 5 download kills, source changed between kill and resume) |

About 12,900 honest files moved in the final pass, and about 12,600 more in the first pass on the unfixed
build. The 7 single-file renames in the honest run are the receiver's file name sanitizer working as designed
(`"`, tab, newline, `<>`, the 200-byte cap, `CON.txt` → `_CON.txt`, `.hidden` → `hidden`); the content
matched in every case.

## Strategies

| Strategy | Expected | Actual (before fix) | Bug? | Fix |
|---|---|---|---|---|
| Sizes 0, 1, 15–17, chunk ±1, part ±1, 16 MiB ±1, 24 MiB+5, 33/57 MiB, 100 MiB, 100 MiB+1 | round trip; +1 over tier rejected at init | as expected | no | |
| Odd names: unicode, emoji, 200+ chars, `.hidden`, `CON.txt`, `<img onerror>`, tab, newline | round trip; name sanitized on receipt | as expected | no | |
| Multi-file uploads (260) and nested folders (76, up to 160 files each) | tree identical | as expected | no | |
| 300 concurrent uploads | all succeed, unique ids | some inits answered 503 "worker restarted mid-request" | environment (Miniflare, also before fixes) | bot retries init like a client |
| init: ctSize <16, negative, float, string, 2^60, 1e300; expiryDays 0/7/30/'1'; bad salt/manifest; garbage/huge/chunked/truncated JSON | 400/411/413 | as expected | no | |
| PUT part 0, -1, n>count, `1e3`, short/long body, Content-Length lie, chunked, other id's token, forged/truncated/expired token, guessed HMAC keys | 4xx | as expected | no | |
| complete: empty list, wrong etag, duplicate part, extra part | 400 | as expected | no | |
| complete with a short part list | 400, upload still finishable | R2 completed short, size check 422 **deleted the whole upload** | **yes (#3)** | c4b7807 |
| complete with parts out of order | 400 | 200 locally (corrupt order; recipient's decrypt rejects it) | **yes (#3)** | c4b7807 |
| 8 parallel PUTs of one part, then complete | last-completed etag's bytes served | as expected | no | |
| 10 parallel completes | all 200, served | as expected | no | |
| complete while a slow PUT of the same part streams | completes, right size | as expected | no | |
| DELETE mid-upload, then PUT/complete with the old token | cannot revive | as expected | no | |
| DELETE racing complete | never a record without a file | complete could publish a record after DELETE removed the object: info 200, payload 404 | **yes (#1)** | c4b7807 |
| DELETE wrong/empty owner secret; upload token as owner secret and back | 403/401 | as expected | no | |
| PUT after complete | served bytes unchanged | as expected | no | |
| Re-PUT one part in a loop with a valid token | rate limited | unlimited R2 Class A operations per token | **yes (#2)** | c4b7807 |
| Range: `0-0`, `0-`, `-1`, `-5000`, past end, `-0`, `5-1`, multi-range, `bits=`, whitespace, 20-digit numbers, leading zeros | RFC 9110 | as expected (invalid ranges ignored with a 200) | no | |
| Range `Bytes=0-9` (unit is case-insensitive) | 206 | ignored, full 200 | **yes (#6, minor)** | c4b7807 |
| Id scanning: uploading, unknown, lowercase, `IIIIIIII`, `UUUUUUUU` | 404, nothing leaks | as expected | no | |
| `/d/` odd ids, `/../`, encoded traversal, `/.dev.vars`, `/receive.html`, source maps | no 5xx, nothing private served | as expected | no | |
| HEAD `/d/:id` (link unfurlers) | 200 | JSON 404 | **yes (#5, minor)** | c4b7807 |
| Exception inside a handler (KV/R2 outage) | JSON 500 with security headers | platform error page | **yes (#4, minor)** | c4b7807 |
| RL_INIT 6th init, RL_READ 61st read, 429 + Retry-After | 429 | as expected | no | |
| `X-Forwarded-For` / `X-Real-IP` / `True-Client-IP` spoofing | no fresh bucket | as expected (keyed on `CF-Connecting-IP`, which Cloudflare sets) | no | |
| Slowloris: 1 byte per 500 ms; 50 idle connections | others still served | as expected | no | |
| Manifest names `../../x`, `/etc/x`, `C:\x`, `..\..\x`, `''`, `.`, `..`, NUL, `CON`, `aux.txt`, 5000 chars, `‥∕`, fullwidth dots, RTL override | one file inside the save dir | as expected | no | |
| Manifest odd types (string/float/negative/2^62 size, size ≠ payload, `zipped: "true"`, arrays, nulls) | clean `corrupted` | as expected | no | |
| Manifest size near 2^63 from a hostile server | rejected | `ctLen` overflowed to a negative number | **yes (#14)** | 780c448 |
| Bit flip, flipped final tag, swapped chunks, dropped final chunk, duplicated chunk, appended bytes, wrong salt, wrong secret | fail, nothing written | as expected | no | |
| Existing file or folder with the same name in the save dir; same share downloaded twice | never overwritten | as expected (`name (1)`) | no | |
| Zip slip: `../`, deep `../`, absolute, `C:\`, `C:x`, `..\`, UNC, NUL, symlink then write through it, symlink to `..` | nothing outside the save dir | as expected (rejected) | no | |
| Zip with duplicate entry names | both kept | **second silently overwrote the first** | **yes (#8)** | 780c448 |
| Zip names differing only in case or NFC/NFD (honest Linux → macOS) | both kept | **one silently lost** | **yes (#8)** | 780c448 |
| Zip names legal on the sender's OS: `a:b.txt`, `aux.c`, `sub/CON.txt`, `x?.md` | extracted with safe names | **whole archive failed for every recipient, download deleted** | **yes (#9)** | 780c448 |
| Deflate bomb: 0.5 MiB share → 512 MiB | refused | **512 MiB written** (cap was 5 GiB whatever the share size) | **yes (#7)** | 780c448 |
| 20,000 empty entries; declared sizes that lie; file/dir with the same name; empty archive | safe | as expected | no | |
| Stalled payload or half-open connection | fails, resumable | **hung forever** (no read timeout) | **yes (#10)** | 780c448 |
| Captive portal answering 200 with HTML | retryable failure | `invalidRequest`, which the app treats as permanent and **aborts the upload** | **yes (#11)** | 780c448 |
| Symlink planted as `<name>.<id>.odin-part` | never followed | target truncated and overwritten | **yes (#13, needs a local attacker)** | 780c448 |
| Share named `.npmrc` / `.envrc` saved with the CLI's default `-o .` | no dotfile dropped | dotfile created in the current folder | **yes (#12)** | 780c448 |
| C1 controls, `COM¹`, `CONIN$` in names | sanitized | passed through | **yes (#12, minor)** | 780c448 |
| Zip entry name with ESC/BEL (OSC 52 clipboard write) printed by the CLI/TUI | escaped | printed raw | **yes (#15)** | e5428a6 |
| Plaintext multi-file temp zip | private to the user | world-readable in the temp root | **yes (#16)** | 22ccdd5 |
| Upper-cased link `HTTPS://…/D/ID#SECRET` | parses | rejected | **yes (#17, minor)** | 22ccdd5 |
| Receive page names with zero-width / invisible characters | stripped | shown | **yes (#18, minor)** | 9692634 |
| Resume after SIGKILL (upload, download) | resumes, bytes match | as expected | no | |
| Source changed (size) between kill and resume | abort, new secret | as expected | no | |
| Source edited in place with size and mtime restored, then resumed | detected | **not detected** (see open item O3) | design limit | open |
| CLI: lowercase / O-I-L codes, `U`, truncated, no fragment, unknown id, wrong secret, `-o` on a file | sane exit codes, no traces | as expected | no | |
| XSS through filenames on the receive page | text only | as expected (`textContent` only, strict CSP) | no | |
| KV TTL vs `expiryDays` | access ends at expiry | checked by review only (Miniflare can't move time); matches the spec | no | |

## Bugs (all fixed with a test that fails without the fix)

| # | Severity | Where | Bug | Test |
|---|---|---|---|---|
| 1 | medium | `odin-worker/src/handlers/uploads.ts` complete | DELETE during complete left a live record with no object | `v3.test.ts` "a DELETE that lands while complete runs…" |
| 2 | medium | `uploads.ts` part/complete | no rate limit: one token could spend unlimited R2 ops → new optional `RL_PART` binding (1200/min/IP) | "429 past the RL_PART limit…" |
| 3 | low-med | `uploads.ts` complete | short/reordered part list accepted; a short one destroyed a resumable upload | "complete takes only parts 1..partCount in order…" |
| 4 | low | `src/index.ts` | unhandled exception → platform error page | "an exception becomes a JSON 500…" |
| 5 | low | `src/index.ts` | HEAD `/d/:id` → 404 | "answers HEAD /d/:id…" |
| 6 | low | `handlers/files.ts` | Range unit case-sensitive | "parseRange treats the unit case-insensitively" |
| 7 | medium | `odin_repository.dart` download | decompression bomb up to 5 GiB | "a deflate bomb cannot expand past the downloaded archive" |
| 8 | medium | `extractZip` | colliding entries silently overwritten (data loss) | "duplicate and case- or normalization-colliding entries all survive" |
| 9 | medium | `extractZip` | names legal on POSIX failed every extraction and the download was deleted | "names that only some OSes allow are mapped, not fatal" |
| 10 | medium | repository transfers | no read/stall timeout: hangs forever | "a stalled payload fails (resumable) instead of hanging" |
| 11 | medium | `_map` / `_failureFrom` | non-JSON 200 permanently aborted an upload | "a non-JSON 200 (captive portal) is retryable…" |
| 12 | low-med | `safeFileName` | leading dots, C1 controls, more Windows devices | "safeFileName drops leading dots…" |
| 13 | low | download | planted symlink part file followed | "a symlink planted as the partial download is never followed" |
| 14 | low | `_open` | size near 2^63 overflowed `ctLen` | "a manifest size past the largest tier is rejected" |
| 15 | low-med | `odin_cli` cli/tui | terminal escape injection | `odin_cli/test/swarm_hardening_test.dart` |
| 16 | low | `upload_preparation.dart` | plaintext temp zip readable by other users | `odin_core/test/swarm_hardening_test.dart` (0700 dir, cleanup) |
| 17 | low | `share_code.dart` | upper-case link rejected | same file |
| 18 | low | `public/receive.js` | zero-width characters in shown names | `receive_page.test.ts` |

## Code review (gemini-4-neon, xhigh) and follow-ups

The reviewer verified each fix above and found more, fixed with tests in `ef5c02d`, `b663cc3`, `ff98297`;
the logger follow-up is in its own commit:

- **Worker:** complete now checks the object before the KV write too (no put+delete on one key);
  RL_PART runs after the token check, so unauthenticated peers on a shared IP can't use up an uploader's
  quota; empty or oversized etags are refused; HEAD error responses have no body; `/D/:id` routes.
- **Receive page:** more invisible characters stripped; Windows device names aligned with `odin_core`;
  `parseShareCode` accepts `/D/`.
- **Core:** `safeFileName(' ' * 195 + '.npmrc')` still produced `.npmrc`, now fixed. Archives with `foo`
  and `foo/bar.txt` (implicit parent folders) failed to extract, now fixed. `_freePath` was O(n²) on
  many duplicate entries. Dotted folder collisions now give `v1.2 (1)`. Zip64 offsets past the file are
  rejected. Cancel during a stalled download now returns at once. Error bodies have a timeout. The part
  upload uses an idle-progress watchdog instead of a total send budget, which had broken 30–45 KiB/s
  links. Dio JSON parsing is off, so a truncated JSON 200 is retryable instead of deleting the upload.
  `init`, etag and `expiresAt` responses are validated.
- **Temp zips:** private folders are named `odin-upload-*`; `deleteTempZip` removes only those; the app's
  cache sweep (`sweepTempZips`) now also finds zips inside them (my first fix had stopped that); temp zips
  are removed after permanent failures and stale-upload cleanup, and in CLI/TUI abort paths.
- **CLI/TUI:** the remaining unsanitized outputs are wrapped, and bidi marks and line separators are added.
- **App logger (follow-up):** secrets in upper-cased `/D/` links were not redacted in logs.

Reported, not fixed:
- **O6, product decision:** a transient R2 error in PUT part or complete returns 400, which the app
  treats as permanent and deletes the upload. (a) map unknown R2 errors to 503; (b) on error, check the
  record and return 404 / 400 / 503.
- **O7:** DELETE and complete still aren't linearizable across KV and R2 (narrow windows remain).
  (a) accept and document; (b) a Durable Object per upload.
- **O8:** app deep links (`router.dart`) don't route `/D/` links. Odin's own links are lower-case.
- **O9:** `odin-worker/README.md` doesn't mention RL_PART yet (it is in `wrangler.toml.example`).

## Open (not fixed here)

- **O1, product decision: maximum entries per share.** A hostile 100 MiB share holding about 1.3M empty
  zip entries makes the receiver build that many header objects (measured: 60k entries ≈ 340 MiB RSS), so
  the app runs out of memory. Options: (a) cap entries (e.g. 100k) at upload and at extraction; (b) parse
  the central directory as a stream.
- **O2, product decision: keep the archive when extraction fails.** It is still deleted (the existing
  tests require "nothing written"). After fix #9, honest archives rarely fail, so this matters less.
- **O3, hardening: in-place edits with mtime restored.** Resume checks only size and mtime. Persisting and
  checking `ctime` would catch it and avoid any chance of nonce reuse on a re-sent part.
- **O4: concurrent downloads of the same share into the same folder** (two CLI processes) can corrupt the
  partial file; the app runs one download at a time.
- **O5: R2 lifecycle margin.** If R2 dates a multipart object from upload start, the `d1/` rule can delete
  a file at the same moment its KV expiry ends. This can't be checked locally; consider one extra day per rule.
