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
kvflag=""; [ "$scope" = "--local" ] && kvflag="--preview" # wrangler dev stores under the preview namespace
wr() { npx --no-install wrangler "$@" $scope; }

keys="$(wr kv key list --binding KV_METADATA $kvflag --prefix report: 2>/dev/null | node -e '
  const k = JSON.parse(require("fs").readFileSync(0, "utf8"));
  console.log(k.map(x => x.name).join("\n"));')"
[ -n "$keys" ] || { echo "no reports"; exit 0; }

tmp="$(mktemp)"; trap 'rm -f "$tmp"' EXIT
while IFS= read -r key; do
  wr kv key get "$key" --binding KV_METADATA $kvflag --text 2>/dev/null >> "$tmp" && echo >> "$tmp"
done <<< "$keys"

node -e '
  const rows = require("fs").readFileSync(process.argv[1], "utf8").split("\n").filter(Boolean)
    .map(l => JSON.parse(l)).sort((a, b) => b.at.localeCompare(a.at));
  for (const r of rows) {
    console.log(`${r.at}  ${r.id}  ${r.reason}  ${r.country ?? "-"}`);
    if (r.details) console.log(`    details: ${r.details}`);
    if (r.contact) console.log(`    contact: ${r.contact}`);
    console.log(`    link: ${r.link ?? "(key not shared)"}`);
  }
' "$tmp"
