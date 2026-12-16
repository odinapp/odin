#!/usr/bin/env bash
# List abuse reports, newest first: id, reason, country, time, details, link.
#   tool/admin/reports.sh [--local]
# --local reads `wrangler dev`'s local storage instead of production.
# Output contains links with keys and reporter emails: do not paste it anywhere public.
set -euo pipefail

scope="--remote"
for a in "$@"; do
  case "$a" in
    --local) scope="--local" ;;
    -h|--help) sed -n '2,5p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown flag: $a" >&2; exit 2 ;;
  esac
done

cd "$(dirname "$0")/../../odin-worker"
[ -f wrangler.toml ] || { echo "odin-worker/wrangler.toml is missing (copy wrangler.toml.example)" >&2; exit 2; }
kvflags=()
if [ "$scope" = "--local" ]; then kvflags=(--preview); fi
wr() { npx --no-install wrangler "$@" "$scope"; }

list_json="$(wr kv key list --binding KV_METADATA ${kvflags[@]+"${kvflags[@]}"} --prefix report:)"
keys="$(printf '%s' "$list_json" | node -e '
  const k = JSON.parse(require("fs").readFileSync(0, "utf8"));
  if (!Array.isArray(k)) throw new Error("unexpected kv list output");
  console.log(k.map(x => x && typeof x.name === "string" ? x.name : "").filter(Boolean).join("\n"));')"
[ -n "$keys" ] || { echo "no reports"; exit 0; }

tmp="$(mktemp)"
trap 'rm -f "${tmp:-}"' EXIT
while IFS= read -r key; do
  [ -n "$key" ] || continue
  val="$(wr kv key get "$key" --binding KV_METADATA ${kvflags[@]+"${kvflags[@]}"} --text)"
  if [ -z "$val" ] || [ "$val" = "Value not found" ]; then continue; fi
  printf '%s\n' "$val" >> "$tmp"
done <<< "$keys"

node -e '
  const clean = v => String(v ?? "")
    .replace(/\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)/g, "")
    .replace(/\x1b[PX^_][\s\S]*?(?:\x1b\\|\x07)/g, "")
    .replace(/\x1b\[[0-?]*[ -/]*[@-~]/g, "")
    .replace(/\x1b[@-Z\\-_]/g, "")
    .replace(/\x9b[0-?]*[ -/]*[@-~]/g, "")
    .replace(/\x9d[^\x07\x9c]*(?:\x07|\x9c)/g, "")
    .replace(/[\x90\x98\x9e\x9f][\s\S]*?(?:\x9c|\x07)/g, "")
    .replace(/[\r\n\t]+/g, " ")
    .replace(/[\x00-\x1f\x7f-\x9f\u061c\u200e\u200f\u2028\u2029\u202a-\u202e\u2066-\u2069]/g, "");
  const rows = [];
  for (const line of require("fs").readFileSync(process.argv[1], "utf8").split("\n")) {
    if (!line.trim()) continue;
    try {
      const v = JSON.parse(line);
      if (v && typeof v === "object" && !Array.isArray(v)) rows.push(v);
    } catch {}
  }
  if (rows.length === 0) {
    console.log("no reports");
    process.exit(0);
  }
  rows.sort((a, b) => String(b.at ?? "").localeCompare(String(a.at ?? "")));
  for (const r of rows) {
    console.log(`${clean(r.at)}  ${clean(r.id)}  ${clean(r.reason)}  ${clean(r.country ?? "-")}`);
    if (r.details) console.log(`    details: ${clean(r.details)}`);
    if (r.contact) console.log(`    contact: ${clean(r.contact)}`);
    console.log(`    link: ${r.link ? clean(r.link) : "(key not shared)"}`);
  }
' "$tmp"
