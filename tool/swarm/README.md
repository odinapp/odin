# Odin swarm harness

Bots that send and receive thousands of files through a **local** worker and attack it with hostile
clients and hostile shares. Every bot refuses a base URL whose host isn't `127.0.0.1` or `localhost`.
Results and the bug list are in [LEDGER.md](LEDGER.md).

## 1. Start the local workers

`wrangler dev --local` uses Miniflare's local R2 and KV, persisted under `.state/`. Never `--remote`.

```bash
cd tool/swarm
printf 'UPLOAD_TOKEN_KEY=swarm-throwaway-%s\n' "$(openssl rand -hex 16)" > .dev.vars   # gitignored
W=../../odin-worker/node_modules/.bin/wrangler   # run `npm ci` in odin-worker first
$W dev --local -c wrangler.high.toml --port 8787 --ip 127.0.0.1 --persist-to .state/high   # huge rate limits
$W dev --local -c wrangler.real.toml --port 8788 --ip 127.0.0.1 --persist-to .state/real   # production limits
```

## 2. Run the bots (one command each)

| Part | Command | What it does |
|---|---|---|
| Honest volume | `cd dart && fvm dart pub get && fvm dart build cli -t bin/honest.dart -o ../out/honest && cd .. && for s in 0 1 2; do out/honest/bundle/bin/honest --shard $s/3 --conc 6 --work /tmp/odin-swarm-$s & done; wait` | About 10,800 files in 1,774 uploads through the real `odin_core` client: size boundaries (0, 1, chunk ±1, part ±1, multi-part, the 100 MiB tier edge and +1), odd names, multi-file uploads and nested folders. Every download is checked by sha256. |
| Hostile HTTP | `node hostile.mjs` | Raw-HTTP attacks: floods, races on one upload id, malformed parts and completes, tier abuse, Range abuse, id enumeration, rate-limit spoofing, slowloris. |
| Hostile shares | `cd dart && fvm dart run bin/hostile_receiver.dart` | A sender who knows the secret seals hostile manifests, tampered payloads and hostile zips, then the real receiver downloads them into a sandbox, which is checked for escapes and overwrites. |
| CLI | `node cli_bot.mjs --n 300 --rebuild 1` | 300 transfers through the compiled `odin` CLI, plus hostile CLI input. |
| Resume after kill | `cd dart && fvm dart run bin/resume_bot.dart` | SIGKILLs upload and download processes at random points, then resumes them in a new process, including a source file that changed in between. |

`out/` and `.state/` are gitignored. To run only some hostile cases: `ONLY=races,flood node hostile.mjs`.
