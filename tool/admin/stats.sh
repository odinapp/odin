#!/usr/bin/env bash
# Show Odin's anonymous totals: how many uploads, downloads, refusals, errors and front-page visits.
#   tool/admin/stats.sh [days]     (default 7, at most 90)
# Needs CLOUDFLARE_API_TOKEN with "Account Analytics: Read". Reads only.
set -euo pipefail

days="${1:-7}"
case "$days" in
  -h|--help) sed -n '2,4p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
  ''|*[!0-9]*) echo "days must be a whole number" >&2; exit 2 ;;
esac
{ [ "$days" -ge 1 ] && [ "$days" -le 90 ]; } || { echo "days must be 1 to 90" >&2; exit 2; }
: "${CLOUDFLARE_API_TOKEN:?set CLOUDFLARE_API_TOKEN (Account Analytics: Read)}"

toml="$(cd "$(dirname "$0")/../../odin-worker" && pwd)/wrangler.toml"
account="$(sed -nE 's/^account_id *= *"([0-9a-f]{32})".*/\1/p' "$toml" 2>/dev/null | head -1)"
[ -n "$account" ] || { echo "no account_id in odin-worker/wrangler.toml" >&2; exit 2; }

# _sample_interval corrects for sampling at high volume.
query="SELECT blob1 AS event, blob2 AS client, blob3 AS plan, blob4 AS size, blob5 AS days, blob6 AS detail,
  SUM(_sample_interval) AS total FROM odin_totals WHERE timestamp > NOW() - INTERVAL '$days' DAY
  GROUP BY event, client, plan, size, days, detail ORDER BY event, total DESC FORMAT JSON"
# The token goes in through stdin, so it never shows up in the process list.
printf 'header = "Authorization: Bearer %s"\n' "$CLOUDFLARE_API_TOKEN" |
  curl -sS --fail-with-body --max-time 30 -K - --data-binary "$query" \
    "https://api.cloudflare.com/client/v4/accounts/$account/analytics_engine/sql" |
  node -e '
    const { data } = JSON.parse(require("fs").readFileSync(0, "utf8"));
    if (!data.length) console.log("nothing counted yet");
    else console.table(data.map((r) => ({ ...r, total: Number(r.total) })));'
